/*
 * polianka-exec: apply a Landlock ruleset to self, set no_new_privs, execvp argv.
 * See docs/landlock.md. Constants are defined locally so the build does not
 * depend on the installed kernel headers' Landlock ABI level.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <dirent.h>
#include <limits.h>

#ifndef __NR_landlock_create_ruleset
#define __NR_landlock_create_ruleset 444
#define __NR_landlock_add_rule 445
#define __NR_landlock_restrict_self 446
#endif

#define FS_EXECUTE (1ULL << 0)
#define FS_WRITE_FILE (1ULL << 1)
#define FS_READ_FILE (1ULL << 2)
#define FS_READ_DIR (1ULL << 3)
#define FS_REMOVE_DIR (1ULL << 4)
#define FS_REMOVE_FILE (1ULL << 5)
#define FS_MAKE_CHAR (1ULL << 6)
#define FS_MAKE_DIR (1ULL << 7)
#define FS_MAKE_REG (1ULL << 8)
#define FS_MAKE_SOCK (1ULL << 9)
#define FS_MAKE_FIFO (1ULL << 10)
#define FS_MAKE_BLOCK (1ULL << 11)
#define FS_MAKE_SYM (1ULL << 12)
#define FS_REFER (1ULL << 13)    /* ABI 2 */
#define FS_TRUNCATE (1ULL << 14) /* ABI 3 */
#define FS_IOCTL_DEV (1ULL << 15) /* ABI 5 */
#define NET_BIND_TCP (1ULL << 0)  /* ABI 4 */
#define NET_CONNECT_TCP (1ULL << 1)
#define SCOPE_ABSTRACT_UNIX (1ULL << 0) /* ABI 6 */
#define SCOPE_SIGNAL (1ULL << 1)

#define RULE_PATH_BENEATH 1
#define RULE_NET_PORT 2
#define CREATE_RULESET_VERSION (1U << 0)

struct ruleset_attr {
	uint64_t handled_access_fs;
	uint64_t handled_access_net;
	uint64_t scoped;
};
struct path_beneath_attr {
	uint64_t allowed_access;
	int32_t parent_fd;
} __attribute__((packed));
struct net_port_attr {
	uint64_t allowed_access;
	uint64_t port;
};

#define FS_READ (FS_READ_FILE | FS_READ_DIR)
#define FS_ALL_V1 ((1ULL << 13) - 1)
#define FS_ALL (FS_ALL_V1 | FS_REFER | FS_TRUNCATE | FS_IOCTL_DEV)
#define FS_NODELETE (FS_EXECUTE | FS_READ | FS_WRITE_FILE | FS_MAKE_DIR | FS_MAKE_REG | FS_MAKE_SYM | FS_MAKE_SOCK | FS_MAKE_FIFO)

enum { P_RW, P_NODELETE, P_RO, P_NOEXEC, P_DEV, P_PROC };
static const uint64_t profile_rights[] = {
	[P_RW] = FS_ALL,
	[P_NODELETE] = FS_NODELETE,
	[P_RO] = FS_READ | FS_EXECUTE,
	[P_NOEXEC] = FS_READ,
	[P_DEV] = FS_READ | FS_WRITE_FILE | FS_IOCTL_DEV,
	/* /proc: read, plus open-for-write of existing files (O_TRUNC included). CUDA names its
	 * threads by opening /proc/self/task/<tid>/comm O_WRONLY|O_CREAT|O_TRUNC and fails init with
	 * error 304 when that is denied. No MAKE_* or REMOVE_*: procfs cannot create or unlink anyway. */
	[P_PROC] = FS_READ | FS_WRITE_FILE | FS_TRUNCATE | FS_IOCTL_DEV,
};
static const char *profile_names[] = {"rw", "nodelete", "ro", "noexec", "dev", "proc"};

#define MAXP 8192 /* ports; paths grow on demand (carving a crowded dir like a shared /tmp adds one per entry) */
struct prule { int kind; const char *path; char *real; /* realpath of a --noexec path */ };
static struct prule *prules;
static int nprules, capprules, nuser; /* nuser: rules from argv, the only ones with a realpath */
static int deny_ports[MAXP], ndeny, allow_ports[MAXP], nallow;
static int verbose;

static void die(const char *m) { fprintf(stderr, "polianka-exec: %s\n", m); exit(126); }
static void usage(void) {
	fprintf(stderr,
	        "usage: polianka-exec [--rw P] [--nodelete P] [--ro P] [--noexec P]\n"
	        "  [--deny-tcp-connect PORT]... [--allow-tcp-connect PORT]... [--net-default deny|allow]\n"
	        "  [--scope-signals] [--scope-abstract-unix] [--no-default-ro] [--require-abi N]\n"
	        "  [--verbose] -- cmd [args...]\n");
	exit(2);
}
static void addp(int k, const char *p) {
	if (nprules == capprules) {
		capprules = capprules ? 2 * capprules : 256;
		prules = realloc(prules, capprules * sizeof *prules);
		if (!prules) die("out of memory for paths");
	}
	prules[nprules++] = (struct prule){k, p, NULL};
}
static int port(const char *s) {
	char *e; long v = strtol(s, &e, 10);
	if (*e || v < 0 || v > 65535) die("bad port");
	return (int)v;
}

/* Is dir an ancestor-or-equal of some noexec path? (1 = equal, 2 = strict ancestor) */
static int noexec_rel(const char *dir) {
	size_t dl = strlen(dir);
	int r = 0;
	for (int k = 0; k < nuser; k++) {
		if (prules[k].kind != P_NOEXEC || !prules[k].real) continue;
		const char *n = prules[k].real;
		if (!strcmp(n, dir)) return 1;
		if (!strcmp(dir, "/") || (!strncmp(n, dir, dl) && n[dl] == '/')) r = 2;
	}
	return r;
}
static void carve_exec(const char *dir) {
	DIR *d = opendir(dir);
	if (!d) return;
	struct dirent *e;
	char buf[PATH_MAX];
	while ((e = readdir(d))) {
		if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
		snprintf(buf, sizeof buf, "%s%s%s", dir, strcmp(dir, "/") ? "/" : "", e->d_name);
		int rel = noexec_rel(buf);
		if (rel == 1) continue;
		if (rel == 2) { carve_exec(buf); continue; }
		addp(P_RO, strdup(buf));
	}
	closedir(d);
}

int main(int argc, char **argv) {
	int default_ro = 1, require_abi = 0, net_deny_default = -1, scope_sig = 0, scope_unix = 0, i;
	for (i = 1; i < argc; i++) {
		const char *a = argv[i];
#define ARG() (i + 1 < argc ? argv[++i] : (usage(), (char *)0))
		if (!strcmp(a, "--")) { i++; break; }
		else if (!strcmp(a, "--rw")) addp(P_RW, ARG());
		else if (!strcmp(a, "--nodelete")) addp(P_NODELETE, ARG());
		else if (!strcmp(a, "--ro")) addp(P_RO, ARG());
		else if (!strcmp(a, "--noexec")) addp(P_NOEXEC, ARG());
		else if (!strcmp(a, "--deny-tcp-connect")) { if (ndeny >= MAXP) die("too many ports"); deny_ports[ndeny++] = port(ARG()); }
		else if (!strcmp(a, "--allow-tcp-connect")) { if (nallow >= MAXP) die("too many ports"); allow_ports[nallow++] = port(ARG()); }
		else if (!strcmp(a, "--net-default")) {
			const char *v = ARG();
			if (!strcmp(v, "deny")) net_deny_default = 1;
			else if (!strcmp(v, "allow")) net_deny_default = 0;
			else usage();
		}
		else if (!strcmp(a, "--scope-signals")) scope_sig = 1;
		else if (!strcmp(a, "--scope-abstract-unix")) scope_unix = 1;
		else if (!strcmp(a, "--no-default-ro")) default_ro = 0;
		else if (!strcmp(a, "--require-abi")) require_abi = atoi(ARG());
		else if (!strcmp(a, "--verbose")) verbose = 1;
		else if (!strcmp(a, "-h") || !strcmp(a, "--help")) usage();
		else if (a[0] == '-') { fprintf(stderr, "polianka-exec: unknown flag %s\n", a); usage(); }
		else break;
	}
	if (i >= argc) usage();
	char **cmd = argv + i;
	if (net_deny_default == -1) net_deny_default = nallow > 0 && ndeny == 0;
	if (net_deny_default && ndeny) die("--deny-tcp-connect is meaningless with --net-default deny");
	if (!net_deny_default && nallow) die("--allow-tcp-connect requires --net-default deny");

	int abi = (int)syscall(__NR_landlock_create_ruleset, NULL, 0, CREATE_RULESET_VERSION);
	if (abi < 0) abi = 0;
	if (require_abi && abi < require_abi) {
		fprintf(stderr, "polianka-exec: Landlock ABI %d < required %d (%s); refusing to run\n", abi, require_abi,
		        abi ? "kernel too old" : strerror(errno));
		return 126;
	}
	if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) die("PR_SET_NO_NEW_PRIVS failed");
	if (abi == 0) {
		fprintf(stderr, "polianka-exec: WARNING: Landlock unavailable; running UNSANDBOXED\n");
		execvp(cmd[0], cmd);
		perror("polianka-exec: execvp");
		return 127;
	}

	uint64_t fs_mask = FS_ALL_V1;
	if (abi >= 2) fs_mask |= FS_REFER;
	if (abi >= 3) fs_mask |= FS_TRUNCATE;
	if (abi >= 5) fs_mask |= FS_IOCTL_DEV;
	int want_net = ndeny || nallow || net_deny_default;
	int want_scope = scope_sig || scope_unix;
	if (abi < 3) fprintf(stderr, "polianka-exec: WARNING: Landlock ABI %d: truncate not restrictable (--nodelete weakened)\n", abi);
	if (abi < 2) fprintf(stderr, "polianka-exec: WARNING: Landlock ABI 1: cross-directory rename/link always denied\n");
	if (want_net && abi < 4) { fprintf(stderr, "polianka-exec: WARNING: Landlock ABI %d: TCP rules ignored\n", abi); want_net = 0; }
	if (want_scope && abi < 6) { fprintf(stderr, "polianka-exec: WARNING: Landlock ABI %d: IPC scoping ignored\n", abi); want_scope = 0; }

	struct ruleset_attr ra = {.handled_access_fs = fs_mask};
	if (want_net) ra.handled_access_net = NET_CONNECT_TCP;
	if (want_scope) ra.scoped = (scope_sig ? SCOPE_SIGNAL : 0) | (scope_unix ? SCOPE_ABSTRACT_UNIX : 0);
	size_t rsz = abi >= 6 ? sizeof ra : abi >= 4 ? 16 : 8;
	int rfd = (int)syscall(__NR_landlock_create_ruleset, &ra, rsz, 0);
	if (rfd < 0) { perror("polianka-exec: landlock_create_ruleset"); return 126; }

	/* default runtime access: / read+exec, /dev read/write/ioctl, /proc write-file, /dev/shm rw */
	for (int k = 0; k < nprules; k++)
		if (prules[k].kind == P_NOEXEC) prules[k].real = realpath(prules[k].path, NULL);
	nuser = nprules;
	if (default_ro) {
		/* Landlock rights are inherited (additive) down the tree, so EXECUTE on "/"
		 * would defeat --noexec. Grant read on "/" and exec on every subtree that
		 * does not contain a --noexec path. */
		int nn = 0;
		for (int k = 0; k < nprules; k++) nn += prules[k].kind == P_NOEXEC;
		if (!nn) addp(P_RO, "/");
		else {
			addp(P_NOEXEC, "/");
			carve_exec("/");
		}
		addp(P_DEV, "/dev");
		/* /proc rule covers every pid dir (the rule is on the mount, children included) */
		if (!access("/proc/self", F_OK)) addp(P_PROC, "/proc");
		/* /dev/shm: POSIX semaphores and shared memory (python multiprocessing) create and
		 * unlink files here. bwrap gives each sandbox its own tmpfs, so full rights are private. */
		if (!access("/dev/shm", F_OK)) addp(P_RW, "/dev/shm");
	}
	for (int k = 0; k < nprules; k++) {
		int fd = open(prules[k].path, O_PATH | O_CLOEXEC);
		if (fd < 0) {
			fprintf(stderr, "polianka-exec: --%s %s: %s\n", profile_names[prules[k].kind], prules[k].path, strerror(errno));
			return 126;
		}
		uint64_t acc = profile_rights[prules[k].kind] & fs_mask;
		/* non-directories may only carry file rights */
		struct path_beneath_attr pb = {.allowed_access = acc, .parent_fd = fd};
		if (syscall(__NR_landlock_add_rule, rfd, RULE_PATH_BENEATH, &pb, 0)) {
			if (errno == EINVAL) {
				pb.allowed_access &= FS_EXECUTE | FS_WRITE_FILE | FS_READ_FILE | FS_TRUNCATE | FS_IOCTL_DEV;
				if (!syscall(__NR_landlock_add_rule, rfd, RULE_PATH_BENEATH, &pb, 0)) goto ok;
			}
			fprintf(stderr, "polianka-exec: add_rule %s: %s\n", prules[k].path, strerror(errno));
			return 126;
		}
	ok:
		if (verbose) fprintf(stderr, "polianka-exec: %s %s = %#llx\n", profile_names[prules[k].kind], prules[k].path, (unsigned long long)pb.allowed_access);
		close(fd);
	}
	if (want_net) {
		if (net_deny_default) {
			for (int k = 0; k < nallow; k++) {
				struct net_port_attr np = {NET_CONNECT_TCP, (uint64_t)allow_ports[k]};
				if (syscall(__NR_landlock_add_rule, rfd, RULE_NET_PORT, &np, 0)) { perror("polianka-exec: net rule"); return 126; }
			}
		} else {
			/* Landlock is allow-list only: allow every port except the denied ones. */
			static unsigned char denied[65536];
			for (int k = 0; k < ndeny; k++) denied[deny_ports[k]] = 1;
			for (int p = 0; p < 65536; p++) {
				if (denied[p]) continue;
				struct net_port_attr np = {NET_CONNECT_TCP, (uint64_t)p};
				if (syscall(__NR_landlock_add_rule, rfd, RULE_NET_PORT, &np, 0)) { perror("polianka-exec: net rule"); return 126; }
			}
		}
	}
	if (syscall(__NR_landlock_restrict_self, rfd, 0)) { perror("polianka-exec: landlock_restrict_self"); return 126; }
	close(rfd);
	if (verbose) fprintf(stderr, "polianka-exec: Landlock ABI %d enforced\n", abi);
	execvp(cmd[0], cmd);
	fprintf(stderr, "polianka-exec: execvp %s: %s\n", cmd[0], strerror(errno));
	return 127;
}
