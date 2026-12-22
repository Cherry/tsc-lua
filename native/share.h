/*
 * Work done by copies of the process that make tables the original can use (part of tscnative.c).
 *
 * The original posts jobs (strings). Copies made by fork take them, build a table for each in
 * their own region of shared memory (vendor/luajit/src/lj_region.c) and hand it over by its
 * address, which is the same in every process.
 *
 *   share(count, bytes)   maps a region for each of count copies; false if it cannot
 *   work(i)               in a copy: allocate in region i from here on
 *   post(string)          adds a job and returns its number, or nil when there is no room
 *   take()                in a copy: waits for a job and returns its number and string, or nil
 *                         when there will be none
 *   finish(job, table)    in a copy: hands over the job's table (or nil for a failure)
 *   finished(ms)          waits for a finished job and returns its number and its table, or its
 *                         number, nil and a reason; only nil after ms milliseconds
 *   taker(job)            the copy that took a job, or nil
 *   close()               there will be no more jobs
 *   own()                 once every copy has ended: makes the regions this process's own, so
 *                         later copies of it do not see its changes to them; false if it cannot
 */

#ifndef _WIN32
#include <poll.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#endif

/* No more than a pipe holds bytes, so posting never waits. */
#define SHARE_JOBS (1 << 16)
#define SHARE_TEXT (32 << 20)
#define SHARE_COPIES 64

enum { JOB_POSTED, JOB_TAKEN, JOB_DONE, JOB_FAILED };

typedef struct {
	unsigned text, length;
	int state, taker;
	void *root;
} ShareJob;

/* In memory shared by all processes. Only the original writes posted and text. */
typedef struct {
	int posted, taken, done, closed;
	size_t used[SHARE_COPIES];
	ShareJob jobs[SHARE_JOBS];
	/* The numbers of finished jobs plus one, in the order they finished. */
	int order[SHARE_JOBS];
	char text[SHARE_TEXT];
} ShareControl;

static struct {
	ShareControl *control;
	char *base;
	size_t stride;
	int count, self, read;
	size_t textUsed;
#ifdef _WIN32
	HANDLE section, jobs, done;
#else
	int fd, jobs[2], done[2];
#endif
} share;

#ifdef _WIN32

static int share_commit(void *p, size_t size) {
	return VirtualAlloc(p, size, MEM_COMMIT, PAGE_READWRITE) != NULL;
}

static HANDLE share_section(size_t size, DWORD protect, void **base) {
	HANDLE section = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, protect, (DWORD)((unsigned long long)size >> 32), (DWORD)size, NULL);
	*base = section != NULL ? MapViewOfFile(section, FILE_MAP_ALL_ACCESS, 0, 0, 0) : NULL;
	return section;
}

static int share_map(size_t size) {
	SECURITY_ATTRIBUTES inherit = {sizeof(inherit), NULL, TRUE};
	void *control = NULL, *base = NULL;
	HANDLE section = share_section(sizeof(ShareControl), PAGE_READWRITE, &control);
	if (section != NULL) {
		CloseHandle(section); /* The view keeps it. */
	}
	/* Copies commit the pages of their region as they need them. */
	share.section = control != NULL ? share_section(size, PAGE_READWRITE | SEC_RESERVE, &base) : NULL;
	share.jobs = CreateSemaphoreW(&inherit, 0, 0x7fffffff, NULL);
	share.done = CreateSemaphoreW(&inherit, 0, 0x7fffffff, NULL);
	share.control = (ShareControl *)control;
	share.base = (char *)base;
	return base != NULL && share.jobs != NULL && share.done != NULL;
}

static void share_signal(HANDLE semaphore, int n) {
	ReleaseSemaphore(semaphore, n, NULL);
}

static int share_wait(HANDLE semaphore, int ms) {
	return WaitForSingleObject(semaphore, ms < 0 ? INFINITE : (DWORD)ms) == WAIT_OBJECT_0;
}

#define SHARE_POST_END(q) (share.q)
#define SHARE_WAIT_END(q) (share.q)

/* Views are mapped again for each region, as far as it was used, as copy on write. */
static int share_own(void) {
	const size_t unit = 65536;
	if (!UnmapViewOfFile(share.base)) {
		return 0;
	}
	for (int i = 0; i < share.count; i++) {
		size_t offset = share.stride * (size_t)i;
		size_t used = (share.control->used[i] + unit - 1) & ~(unit - 1);
		if (used > 0 && MapViewOfFileEx(share.section, FILE_MAP_COPY, (DWORD)((unsigned long long)offset >> 32), (DWORD)offset, used, share.base + offset) == NULL) {
			return -1;
		}
		/* Nothing else may be allocated in what is left, as it would count as the region's. */
		VirtualAlloc(share.base + offset + used, share.stride - used, MEM_RESERVE, PAGE_NOACCESS);
	}
	CloseHandle(share.section);
	CloseHandle(share.jobs);
	CloseHandle(share.done);
	return 1;
}

#else

#define share_commit NULL

static int share_file(size_t size) {
	int fd = -1;
#ifdef __linux__
#ifdef SYS_memfd_create
	fd = (int)syscall(SYS_memfd_create, "tsc-lua", 1u /* MFD_CLOEXEC */);
#endif
#else
	/* Not shm_open: macOS refuses to map its memory as copy on write, which share_own needs. */
	const char *dir = getenv("TMPDIR");
	char name[1024];
	snprintf(name, sizeof(name), "%s/tsc-lua-XXXXXX", dir != NULL ? dir : "/tmp");
	fd = mkstemp(name);
	if (fd >= 0) {
		unlink(name);
	}
#endif
	if (fd >= 0 && ftruncate(fd, (off_t)size) != 0) {
		close(fd);
		fd = -1;
	}
	return fd;
}

#ifndef MAP_NORESERVE
#define MAP_NORESERVE 0
#endif

static int share_map(size_t size) {
	/* LuaJIT only takes addresses below 2^47, which Linux on ARM64 exceeds unless given a hint. */
	void *const hint = (void *)((uintptr_t)1 << 44);
	void *control = mmap(NULL, sizeof(ShareControl), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (control == MAP_FAILED) {
		return 0;
	}
	share.control = (ShareControl *)control;
	share.fd = share_file(size);
	if (share.fd < 0) {
		return 0;
	}
	void *base = mmap(hint, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_NORESERVE, share.fd, 0);
	if (base == MAP_FAILED || ((uintptr_t)base + size) >> 47 != 0) {
		return 0;
	}
	share.base = (char *)base;
	return pipe(share.jobs) == 0 && pipe(share.done) == 0;
}

/* A semaphore that works between processes on every system: a pipe holding a byte per unit. */
static void share_signal(int fd, int n) {
	char bytes[256];
	memset(bytes, 0, sizeof(bytes));
	while (n > 0) {
		ssize_t written = write(fd, bytes, n < 256 ? (size_t)n : 256);
		if (written < 0 && errno != EINTR) {
			return;
		}
		n -= written > 0 ? (int)written : 0;
	}
}

static int share_wait(int fd, int ms) {
	char byte;
	for (;;) {
		struct pollfd p = {fd, POLLIN, 0};
		int ready = ms < 0 ? 1 : poll(&p, 1, ms);
		if (ready == 0) {
			return 0;
		}
		if (ready > 0) {
			ssize_t got = read(fd, &byte, 1);
			if (got == 1) {
				return 1;
			}
			if (got == 0) {
				return 0;
			}
		}
		if (errno != EINTR) {
			return 0;
		}
	}
}

#define SHARE_POST_END(q) (share.q[1])
#define SHARE_WAIT_END(q) (share.q[0])

static int share_own(void) {
	const size_t unit = 65536;
	for (int i = 0; i < share.count; i++) {
		size_t offset = share.stride * (size_t)i;
		size_t used = (share.control->used[i] + unit - 1) & ~(unit - 1);
		if (used > 0 && mmap(share.base + offset, used, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED | MAP_NORESERVE, share.fd, (off_t)offset) == MAP_FAILED) {
			return -1;
		}
		/* Nothing else may be allocated in what is left, as it would count as the region's. */
		mmap(share.base + offset + used, share.stride - used, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED | MAP_NORESERVE, -1, 0);
	}
	close(share.fd);
	for (int i = 0; i < 2; i++) {
		close(share.jobs[i]);
		close(share.done[i]);
	}
	return 1;
}

#endif

static int l_share(lua_State *L) {
	int count = (int)luaL_checkinteger(L, 1);
	size_t stride = (size_t)luaL_checknumber(L, 2);
	if (share.control != NULL || count < 1 || count > SHARE_COPIES || !share_map(stride * (size_t)count)) {
		lua_pushboolean(L, 0);
		return 1;
	}
	share.stride = stride;
	share.count = count;
	lua_regionset(L, share.base, stride, count);
	lua_pushboolean(L, 1);
	return 1;
}

static int l_work(lua_State *L) {
	share.self = (int)luaL_checkinteger(L, 1);
	lua_regionenter(L, share.self, share_commit);
	return 0;
}

static int l_post(lua_State *L) {
	size_t length;
	const char *text = luaL_checklstring(L, 1, &length);
	ShareControl *c = share.control;
	int job = c->posted;
	if (job >= SHARE_JOBS || length > SHARE_TEXT - share.textUsed) {
		lua_pushnil(L);
		return 1;
	}
	ShareJob *j = &c->jobs[job];
	memcpy(c->text + share.textUsed, text, length);
	j->text = (unsigned)share.textUsed;
	j->length = (unsigned)length;
	share.textUsed += length;
	__atomic_store_n(&c->posted, job + 1, __ATOMIC_RELEASE);
	share_signal(SHARE_POST_END(jobs), 1);
	lua_pushinteger(L, job);
	return 1;
}

static int l_take(lua_State *L) {
	ShareControl *c = share.control;
	/* A unit is there for each job, and after the last one for each copy. */
	if (!share_wait(SHARE_WAIT_END(jobs), -1)) {
		return 0;
	}
	int job = __atomic_fetch_add(&c->taken, 1, __ATOMIC_ACQ_REL);
	if (job >= __atomic_load_n(&c->posted, __ATOMIC_ACQUIRE)) {
		return 0;
	}
	ShareJob *j = &c->jobs[job];
	j->taker = share.self;
	__atomic_store_n(&j->state, JOB_TAKEN, __ATOMIC_RELEASE);
	lua_pushinteger(L, job);
	lua_pushlstring(L, c->text + j->text, j->length);
	return 2;
}

static int l_finish(lua_State *L) {
	int job = (int)luaL_checkinteger(L, 1);
	ShareControl *c = share.control;
	ShareJob *j = &c->jobs[job];
	int made = lua_istable(L, 2);
	j->root = made ? (void *)lua_topointer(L, 2) : NULL;
	c->used[share.self] = lua_regionused(L);
	__atomic_store_n(&j->state, made ? JOB_DONE : JOB_FAILED, __ATOMIC_RELEASE);
	__atomic_store_n(&c->order[__atomic_fetch_add(&c->done, 1, __ATOMIC_ACQ_REL)], job + 1, __ATOMIC_RELEASE);
	share_signal(SHARE_POST_END(done), 1);
	return 0;
}

static int l_finished(lua_State *L) {
	ShareControl *c = share.control;
	if (!share_wait(SHARE_WAIT_END(done), (int)luaL_checkinteger(L, 1))) {
		return 0;
	}
	int job;
	/* The copy that took this place in the order may not have written its job's number yet. */
	while ((job = __atomic_load_n(&c->order[share.read], __ATOMIC_ACQUIRE)) == 0) {
	}
	share.read++;
	job--;
	ShareJob *j = &c->jobs[job];
	lua_pushinteger(L, job);
	if (__atomic_load_n(&j->state, __ATOMIC_ACQUIRE) == JOB_FAILED) {
		lua_pushnil(L);
		lua_pushliteral(L, "failed");
		return 3;
	}
	if (!lua_regionadopt(L, j->root)) {
		lua_pushnil(L);
		lua_insert(L, -2);
		return 3;
	}
	return 2;
}

static int l_taker(lua_State *L) {
	ShareJob *j = &share.control->jobs[luaL_checkinteger(L, 1)];
	if (__atomic_load_n(&j->state, __ATOMIC_ACQUIRE) == JOB_POSTED) {
		lua_pushnil(L);
	} else {
		lua_pushinteger(L, j->taker);
	}
	return 1;
}

static int l_close(lua_State *L) {
	(void)L;
	share_signal(SHARE_POST_END(jobs), share.count);
	return 0;
}

static int l_own(lua_State *L) {
	int ok = share_own();
	lua_regiondone(L);
	if (ok < 0) {
		/* Part of the heap is gone, so nothing in Lua can run from here on. */
		fputs("tsc-lua: could not map the parsed files\n", stderr);
		exit(1);
	}
	lua_pushboolean(L, ok);
	return 1;
}
