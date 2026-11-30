/* matepad-charged —— 充电上限的系统总线接口
 *
 * 为什么要有这个进程：`/sys/module/dby_chg/parameters/limit_pct` 只有 root
 * 能写，而「平板设置」是普通用户身份的 KCM。电源键那套是 root 守护进程，
 * 亮度那套（matepad-autobright）也是 root + 系统总线，这里照同一个模子来：
 * 拿 org.matepad.ChargeLimit，把写入动作转给 matepad-charge-limit 脚本。
 *
 * 逻辑刻意不在这里重写一遍 —— 校验范围、写 conf、写 sysfs 都留在那个脚本
 * 里（它也能在命令行直接用），本进程只做三件事：
 *   1. 把状态读出来给界面（上限 / 电量 / 充电状态 / 内核是否支持）
 *   2. 收到 SetLimit 时 fork 脚本，把它的失败原样带回调用方
 *   3. 改完发 PropertiesChanged，界面上的数字马上跟着变
 *
 * 没有轮询、没有定时器：只在被问的时候读一次 sysfs，空闲时 RSS 不到 1 MB。
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include <systemd/sd-bus.h>

#define CLI_PATH  "/usr/local/sbin/matepad-charge-limit"
#define CONF_PATH "/etc/matepad/charge.conf"
#define FG_CAPACITY "/sys/class/power_supply/dby-fg/capacity"
#define CHG_STATUS  "/sys/class/power_supply/dby-chg/status"

#define BUS_NAME  "org.matepad.ChargeLimit"
#define OBJ_PATH  "/org/matepad/ChargeLimit"
#define IFACE     "org.matepad.ChargeLimit"

#define LIMIT_MIN 50
#define LIMIT_MAX 100

/* 内建驱动与模块化的路径名不同，按顺序试；都不可读就是内核没这功能。 */
static const char *const param_candidates[] = {
	"/sys/module/dby_chg/parameters/limit_pct",
	"/sys/module/dby-chg/parameters/limit_pct",
	"/sys/module/dby_chg_driver/parameters/limit_pct",
};

static const char *param_path(void)
{
	for (size_t i = 0; i < sizeof(param_candidates) / sizeof(param_candidates[0]); i++)
		if (access(param_candidates[i], R_OK) == 0)
			return param_candidates[i];
	return NULL;
}

static int read_int_file(const char *path)
{
	char buf[32];
	ssize_t n;
	int fd = open(path, O_RDONLY);

	if (fd < 0)
		return -errno;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0)
		return -EIO;
	buf[n] = '\0';
	return atoi(buf);
}

/* 充电状态原样返回 sysfs 的字符串（Charging / Discharging / Full /
 * Not charging），翻译交给界面 —— 这里不猜语言。 */
static const char *state_string(void)
{
	static char buf[32];
	ssize_t n;
	int fd = open(CHG_STATUS, O_RDONLY);

	if (fd < 0)
		return "Unknown";
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0)
		return "Unknown";
	buf[n] = '\0';
	while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r'))
		buf[--n] = '\0';
	return buf;
}

static int p_limit(sd_bus *bus, const char *path, const char *iface,
		   const char *property, sd_bus_message *reply,
		   void *userdata, sd_bus_error *ret_error)
{
	const char *p = param_path();
	int v = LIMIT_MAX;

	(void)bus; (void)path; (void)iface; (void)property;
	(void)userdata; (void)ret_error;
	if (p) {
		int r = read_int_file(p);
		if (r >= LIMIT_MIN && r <= LIMIT_MAX)
			v = r;
	}
	return sd_bus_message_append(reply, "u", (uint32_t)v);
}

static int p_capacity(sd_bus *bus, const char *path, const char *iface,
		      const char *property, sd_bus_message *reply,
		      void *userdata, sd_bus_error *ret_error)
{
	int v = read_int_file(FG_CAPACITY);

	(void)bus; (void)path; (void)iface; (void)property;
	(void)userdata; (void)ret_error;
	if (v < 0 || v > 100)
		v = 0;
	return sd_bus_message_append(reply, "u", (uint32_t)v);
}

static int p_supported(sd_bus *bus, const char *path, const char *iface,
		       const char *property, sd_bus_message *reply,
		       void *userdata, sd_bus_error *ret_error)
{
	(void)bus; (void)path; (void)iface; (void)property;
	(void)userdata; (void)ret_error;
	return sd_bus_message_append(reply, "b", param_path() != NULL);
}

static int p_state(sd_bus *bus, const char *path, const char *iface,
		   const char *property, sd_bus_message *reply,
		   void *userdata, sd_bus_error *ret_error)
{
	(void)bus; (void)path; (void)iface; (void)property;
	(void)userdata; (void)ret_error;
	return sd_bus_message_append(reply, "s", state_string());
}

/* 跑脚本并把它的话原样带回去：界面上的报错要和命令行一致，
 * 否则用户看到「设置失败」却不知道为什么。 */
static int run_cli(int pct, sd_bus_error *ret_error)
{
	char arg[8];
	int fds[2];
	pid_t pid;
	int status = 0;
	char msg[192];
	ssize_t n = 0;

	snprintf(arg, sizeof(arg), "%d", pct);
	if (pipe(fds) < 0)
		return sd_bus_error_set_errno(ret_error, errno);

	pid = fork();
	if (pid < 0) {
		close(fds[0]);
		close(fds[1]);
		return sd_bus_error_set_errno(ret_error, errno);
	}
	if (pid == 0) {
		close(fds[0]);
		dup2(fds[1], STDERR_FILENO);
		dup2(fds[1], STDOUT_FILENO);
		close(fds[1]);
		execl(CLI_PATH, "matepad-charge-limit", arg, (char *)NULL);
		_exit(127);
	}
	close(fds[1]);
	/* 必须读到 EOF 才能关读端：matepad-charge-limit 成功时会打两行
	 * （「上限 N%…」+「（到 N% 停充…）」），只 read 一次就 close 的话，
	 * 第二行写进已关闭的管道会让脚本收到 SIGPIPE 被信号杀死，于是
	 * WIFEXITED 为假、退出码取到垃圾值 —— 表现为「明明写成功却报失败」。
	 * 这里把前 sizeof(msg)-1 字节留下来当错误文本，其余读掉丢给 sink，
	 * 保证写端始终有读者，直到脚本自己退出。 */
	n = 0;
	for (;;) {
		ssize_t k = read(fds[0], msg + n, sizeof(msg) - 1 - (size_t)n);
		if (k <= 0)
			break;
		n += k;
		if ((size_t)n >= sizeof(msg) - 1) {
			char sink[256];
			while (read(fds[0], sink, sizeof(sink)) > 0)
				;
			break;
		}
	}
	close(fds[0]);
	while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
		;
	if (WIFEXITED(status) && WEXITSTATUS(status) == 0)
		return 0;

	if (n > 0) {
		msg[n] = '\0';
		while (n > 0 && (msg[n - 1] == '\n' || msg[n - 1] == '\r'))
			msg[--n] = '\0';
		return sd_bus_error_setf(ret_error, "org.matepad.ChargeLimit.Failed",
					 "%s", msg);
	}
	return sd_bus_error_setf(ret_error, "org.matepad.ChargeLimit.Failed",
				 "matepad-charge-limit 退出码 %d", WEXITSTATUS(status));
}

static int m_set_limit(sd_bus_message *m, void *userdata, sd_bus_error *ret_error)
{
	uint32_t pct;
	int r;
	sd_bus *bus = sd_bus_message_get_bus(m);

	(void)userdata;
	r = sd_bus_message_read(m, "u", &pct);
	if (r < 0)
		return r;
	/* 内核自己也校验，但先在这里挡住能给出人话，
	 * 而不是让界面看到 write(): Invalid argument。 */
	if (pct < LIMIT_MIN || pct > LIMIT_MAX)
		return sd_bus_error_setf(ret_error, SD_BUS_ERROR_INVALID_ARGS,
					 "上限必须在 %d..%d 之间（%d = 不限制）",
					 LIMIT_MIN, LIMIT_MAX, LIMIT_MAX);

	r = run_cli((int)pct, ret_error);
	if (r < 0)
		return r;

	sd_bus_emit_properties_changed(bus, OBJ_PATH, IFACE, "Limit", NULL);
	sd_bus_emit_properties_changed(bus, OBJ_PATH, IFACE, "State", NULL);
	sd_bus_emit_properties_changed(bus, OBJ_PATH, IFACE, "Capacity", NULL);
	return sd_bus_reply_method_return(m, NULL);
}

static const sd_bus_vtable charged_vtable[] = {
	SD_BUS_VTABLE_START(0),
	SD_BUS_METHOD("SetLimit", "u", "", m_set_limit, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_PROPERTY("Limit", "u", p_limit, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
	SD_BUS_PROPERTY("Capacity", "u", p_capacity, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
	SD_BUS_PROPERTY("State", "s", p_state, 0, SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE),
	SD_BUS_PROPERTY("Supported", "b", p_supported, 0, 0),
	SD_BUS_VTABLE_END
};

int main(void)
{
	sd_bus *bus = NULL;
	int r;

	signal(SIGCHLD, SIG_DFL);
	signal(SIGPIPE, SIG_IGN);

	r = sd_bus_open_system(&bus);
	if (r < 0) {
		fprintf(stderr, "matepad-charged: cannot open the system bus: %s\n",
			strerror(-r));
		return 1;
	}
	r = sd_bus_add_object_vtable(bus, NULL, OBJ_PATH, IFACE,
				     charged_vtable, NULL);
	if (r < 0) {
		fprintf(stderr, "matepad-charged: cannot add the vtable: %s\n",
			strerror(-r));
		return 1;
	}
	r = sd_bus_request_name(bus, BUS_NAME, 0);
	if (r < 0) {
		fprintf(stderr, "matepad-charged: cannot own %s: %s\n",
			BUS_NAME, strerror(-r));
		return 1;
	}

	fprintf(stderr, "matepad-charged: %s on the system bus, limit %d%%, "
		"parameter %s\n", BUS_NAME,
		param_path() ? read_int_file(param_path()) : LIMIT_MAX,
		param_path() ? param_path() : "missing");

	for (;;) {
		r = sd_bus_process(bus, NULL);
		if (r < 0) {
			fprintf(stderr, "matepad-charged: bus error: %s\n",
				strerror(-r));
			break;
		}
		if (r > 0)
			continue;	/* drained something, try again at once */
		r = sd_bus_wait(bus, (uint64_t)-1);
		if (r < 0) {
			fprintf(stderr, "matepad-charged: wait failed: %s\n",
				strerror(-r));
			break;
		}
	}

	sd_bus_flush_close_unref(bus);
	return 0;
}
