#define _POSIX_C_SOURCE 200809L

#include <sqlite3.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

struct lockspec {
    off_t offset;
    off_t length;
    int shared;
};

static void die(const char *message)
{
    fprintf(stderr, "shm_helper: %s\n", message);
    exit(1);
}

static void die_errno(const char *message)
{
    fprintf(stderr, "shm_helper: %s: %s\n", message, strerror(errno));
    exit(1);
}

static int64_t mono_ms(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void sleep_us(long us)
{
    struct timespec ts;
    ts.tv_sec = us / 1000000;
    ts.tv_nsec = (us % 1000000) * 1000;
    (void)nanosleep(&ts, NULL);
}

static void sleep_ms(long ms)
{
    sleep_us(ms * 1000);
}

static int exists(const char *path)
{
    return access(path, F_OK) == 0;
}

static void write_file(const char *path, const char *text)
{
    int fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0666);
    size_t n = strlen(text);
    ssize_t w;
    if (fd < 0) {
        die_errno("open flag");
    }
    w = write(fd, text, n);
    if (w < 0 || (size_t)w != n) {
        close(fd);
        die("write flag");
    }
    if (close(fd) != 0) {
        die_errno("close flag");
    }
}

static void sqlite_die(sqlite3 *db, int rc, const char *what)
{
    fprintf(stderr,
            "shm_helper: %s rc=%d ext=%d msg=%s\n",
            what,
            rc,
            db ? sqlite3_extended_errcode(db) : 0,
            db ? sqlite3_errmsg(db) : "no db");
    exit(1);
}

static void sql_exec(sqlite3 *db, const char *sql)
{
    char *err = NULL;
    int rc = sqlite3_exec(db, sql, NULL, NULL, &err);
    if (rc != SQLITE_OK) {
        fprintf(stderr, "shm_helper: sql rc=%d msg=%s sql=%s\n",
                rc, err ? err : "?", sql);
        sqlite3_free(err);
        exit(1);
    }
}

static sqlite3 *open_db(const char *path, int flags)
{
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(path, &db, flags, NULL);
    if (rc != SQLITE_OK) {
        fprintf(stderr, "shm_helper: open %s rc=%d msg=%s\n",
                path, rc, db ? sqlite3_errmsg(db) : "?");
        if (db) {
            (void)sqlite3_close_v2(db);
        }
        exit(1);
    }
    return db;
}

static int cmd_version(void)
{
    printf("version=%s\nsource_id=%s\n",
           sqlite3_libversion(), sqlite3_sourceid());
    fflush(stdout);
    return 0;
}

static int cmd_writer(int argc, char **argv)
{
    const char *db_path;
    const char *ready;
    const char *stop;
    const char *summary;
    int max_commits;
    sqlite3 *db;
    sqlite3_stmt *stmt = NULL;
    unsigned char payload[256];
    int64_t start;
    int commits = 0;
    char buf[128];
    int rc;

    if (argc != 7) {
        die("args writer DB READY STOP SUMMARY MAX_COMMITS");
    }
    db_path = argv[2];
    ready = argv[3];
    stop = argv[4];
    summary = argv[5];
    max_commits = atoi(argv[6]);
    db = open_db(db_path, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
    sqlite3_busy_timeout(db, 0);
    sql_exec(db, "PRAGMA page_size=512");
    sql_exec(db, "PRAGMA journal_mode=WAL");
    sql_exec(db, "PRAGMA synchronous=NORMAL");
    sql_exec(db, "PRAGMA wal_autocheckpoint=0");
    sql_exec(db, "CREATE TABLE IF NOT EXISTS t(id INTEGER PRIMARY KEY, payload BLOB)");
    rc = sqlite3_prepare_v2(db, "INSERT INTO t(payload) VALUES(?)", -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        sqlite_die(db, rc, "prepare insert");
    }
    memset(payload, 0x5a, sizeof(payload));
    rc = sqlite3_bind_blob(stmt, 1, payload, 64, SQLITE_STATIC);
    if (rc != SQLITE_OK) {
        sqlite_die(db, rc, "bind insert");
    }
    start = mono_ms();
    for (;;) {
        rc = sqlite3_step(stmt);
        if (rc != SQLITE_DONE) {
            sqlite_die(db, rc, "insert step");
        }
        rc = sqlite3_reset(stmt);
        if (rc != SQLITE_OK) {
            sqlite_die(db, rc, "insert reset");
        }
        commits += 1;
        if (commits == 1) {
            write_file(ready, "ready\n");
        }
        if (exists(stop) || commits >= max_commits || mono_ms() - start >= 15000) {
            break;
        }
        sleep_us(100);
    }
    sqlite3_finalize(stmt);
    snprintf(buf, sizeof(buf), "commits=%d\n", commits);
    write_file(summary, buf);
    (void)sqlite3_close_v2(db);
    return 0;
}

static int cmd_prepare(int argc, char **argv)
{
    const char *db_path;
    int commits;
    int payload_n;
    sqlite3 *db;
    sqlite3_stmt *stmt = NULL;
    unsigned char *payload;
    int i;
    int rc;

    if (argc != 5) {
        die("args prepare DB COMMITS PAYLOAD_BYTES");
    }
    db_path = argv[2];
    commits = atoi(argv[3]);
    payload_n = atoi(argv[4]);
    if (commits < 1 || payload_n < 0) {
        die("bad prepare arguments");
    }
    db = open_db(db_path, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
    sqlite3_busy_timeout(db, 0);
    sql_exec(db, "PRAGMA journal_mode=WAL");
    sql_exec(db, "PRAGMA synchronous=NORMAL");
    sql_exec(db, "PRAGMA wal_autocheckpoint=0");
    sql_exec(db, "CREATE TABLE IF NOT EXISTS t(id INTEGER PRIMARY KEY, payload BLOB)");
    rc = sqlite3_prepare_v2(db, "INSERT INTO t(id, payload) VALUES(?, ?)", -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        sqlite_die(db, rc, "prepare insert");
    }
    payload = (unsigned char *)malloc(payload_n > 0 ? (size_t)payload_n : 1);
    if (payload == NULL) {
        die("out of memory");
    }
    memset(payload, 0x33, payload_n > 0 ? (size_t)payload_n : 1);
    for (i = 1; i <= commits; i++) {
        sqlite3_reset(stmt);
        sqlite3_clear_bindings(stmt);
        rc = sqlite3_bind_int64(stmt, 1, i);
        if (rc != SQLITE_OK) {
            sqlite_die(db, rc, "bind id");
        }
        rc = sqlite3_bind_blob(stmt, 2, payload, payload_n, SQLITE_STATIC);
        if (rc != SQLITE_OK) {
            sqlite_die(db, rc, "bind payload");
        }
        rc = sqlite3_step(stmt);
        if (rc != SQLITE_DONE) {
            sqlite_die(db, rc, "insert step");
        }
    }
    sqlite3_finalize(stmt);
    free(payload);
    _exit(0);
}

static int cmd_reader(int argc, char **argv)
{
    const char *db_path;
    const char *ready;
    const char *stop;
    const char *summary;
    sqlite3 *db;
    sqlite3_stmt *stmt = NULL;
    int queries = 0;
    int errors = 0;
    int invalid = 0;
    long long min_count = -1;
    long long max_count = -1;
    long long counts[64];
    int distinct = 0;
    char first_error[384];
    int ready_written = 0;
    int64_t start;
    int rc;
    char buf[1024];

    if (argc != 6) {
        die("args reader DB READY STOP SUMMARY");
    }
    db_path = argv[2];
    ready = argv[3];
    stop = argv[4];
    summary = argv[5];
    first_error[0] = '\0';
    db = open_db(db_path, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
    sqlite3_busy_timeout(db, 0);
    rc = sqlite3_prepare_v2(db,
                            "SELECT count(*), coalesce(max(id),0), coalesce(sum(id),0) FROM t",
                            -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        sqlite_die(db, rc, "prepare reader query");
    }
    start = mono_ms();
    for (;;) {
        rc = sqlite3_step(stmt);
        if (rc == SQLITE_ROW) {
            sqlite3_int64 c = sqlite3_column_int64(stmt, 0);
            sqlite3_int64 mx = sqlite3_column_int64(stmt, 1);
            sqlite3_int64 sm = sqlite3_column_int64(stmt, 2);
            int valid;
            int seen = 0;
            int i;
            queries += 1;
            if (c == 0) {
                valid = (mx == 0 && sm == 0);
            } else {
                valid = (mx == c && sm == c * (c + 1) / 2);
            }
            if (!valid) {
                invalid += 1;
                if (first_error[0] == '\0') {
                    snprintf(first_error, sizeof(first_error),
                             "invalid_state count=%lld max=%lld sum=%lld",
                             (long long)c, (long long)mx, (long long)sm);
                }
            }
            if (min_count < 0 || c < min_count) {
                min_count = c;
            }
            if (c > max_count) {
                max_count = c;
            }
            for (i = 0; i < distinct; i++) {
                if (counts[i] == c) {
                    seen = 1;
                    break;
                }
            }
            if (!seen && distinct < 64) {
                counts[distinct] = (long long)c;
                distinct += 1;
            }
            if (!ready_written) {
                write_file(ready, "ready\n");
                ready_written = 1;
            }
        } else if (rc != SQLITE_DONE) {
            errors += 1;
            if (first_error[0] == '\0') {
                snprintf(first_error, sizeof(first_error),
                         "sql_rc=%d ext=%d msg=%s",
                         rc, sqlite3_extended_errcode(db), sqlite3_errmsg(db));
            }
        }
        (void)sqlite3_reset(stmt);
        if (exists(stop) || mono_ms() - start >= 10000) {
            break;
        }
        sleep_us(2000);
    }
    if (!ready_written) {
        write_file(ready, "ready\n");
    }
    snprintf(buf, sizeof(buf),
             "queries=%d distinct=%d errors=%d invalid=%d min_count=%lld max_count=%lld ok=%d first_error=%s\n",
             queries, distinct, errors, invalid,
             min_count, max_count,
             (queries > 0 && errors == 0 && invalid == 0 && distinct >= 2) ? 1 : 0,
             first_error[0] ? first_error : "none");
    write_file(summary, buf);
    sqlite3_finalize(stmt);
    (void)sqlite3_close_v2(db);
    return 0;
}

static int cmd_checkpoint(int argc, char **argv)
{
    const char *db_path;
    const char *mode;
    sqlite3 *db;
    sqlite3_stmt *stmt = NULL;
    char sql[128];
    int rc;

    if (argc != 4) {
        die("args checkpoint DB MODE");
    }
    db_path = argv[2];
    mode = argv[3];
    db = open_db(db_path, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
    sqlite3_busy_timeout(db, 0);
    snprintf(sql, sizeof(sql), "PRAGMA wal_checkpoint(%s)", mode);
    rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        printf("error\t%d\t%d\t%s\n", rc,
               sqlite3_extended_errcode(db), sqlite3_errmsg(db));
        fflush(stdout);
        (void)sqlite3_close_v2(db);
        return 1;
    }
    rc = sqlite3_step(stmt);
    if (rc == SQLITE_ROW) {
        int busy = sqlite3_column_int(stmt, 0);
        int log_frames = sqlite3_column_int(stmt, 1);
        int checkpointed = sqlite3_column_int(stmt, 2);
        printf("busy\t%d\tlog\t%d\tcheckpointed\t%d\n",
               busy, log_frames, checkpointed);
        fflush(stdout);
        sqlite3_finalize(stmt);
        (void)sqlite3_close_v2(db);
        return 0;
    }
    printf("error\t%d\t%d\t%s\n", rc,
           sqlite3_extended_errcode(db), sqlite3_errmsg(db));
    fflush(stdout);
    sqlite3_finalize(stmt);
    (void)sqlite3_close_v2(db);
    return 1;
}

static int cmd_integrity(int argc, char **argv)
{
    sqlite3 *db;
    sqlite3_stmt *stmt = NULL;
    int rows = 0;
    int ok = 1;
    int rc;

    if (argc != 3) {
        die("args integrity DB");
    }
    db = open_db(argv[2], SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
    sqlite3_busy_timeout(db, 0);
    rc = sqlite3_prepare_v2(db, "PRAGMA integrity_check", -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        printf("error\t%d\t%d\t%s\n", rc,
               sqlite3_extended_errcode(db), sqlite3_errmsg(db));
        fflush(stdout);
        (void)sqlite3_close_v2(db);
        return 1;
    }
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        const unsigned char *text = sqlite3_column_text(stmt, 0);
        rows += 1;
        if (text == NULL || strcmp((const char *)text, "ok") != 0) {
            ok = 0;
            printf("row\t%s\n", text ? (const char *)text : "null");
        }
    }
    if (rc != SQLITE_DONE) {
        ok = 0;
        printf("error\t%d\t%d\t%s\n", rc,
               sqlite3_extended_errcode(db), sqlite3_errmsg(db));
    }
    printf("rows=%d ok=%d\n", rows, ok);
    fflush(stdout);
    sqlite3_finalize(stmt);
    (void)sqlite3_close_v2(db);
    return ok ? 0 : 1;
}

static int cmd_reader_hold(int argc, char **argv)
{
    sqlite3 *db;
    sqlite3_stmt *stmt = NULL;
    sqlite3_int64 count;
    int64_t start;
    int rc;
    char buf[128];

    if (argc != 5) {
        die("args reader_hold DB READY RELEASE");
    }
    db = open_db(argv[2], SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
    sqlite3_busy_timeout(db, 0);
    sql_exec(db, "BEGIN");
    rc = sqlite3_prepare_v2(db,
                            "SELECT count(*), coalesce(max(id),0) FROM t",
                            -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        sqlite_die(db, rc, "prepare reader_hold");
    }
    rc = sqlite3_step(stmt);
    if (rc != SQLITE_ROW) {
        sqlite_die(db, rc, "step reader_hold");
    }
    count = sqlite3_column_int64(stmt, 0);
    snprintf(buf, sizeof(buf), "count\t%lld\n", (long long)count);
    write_file(argv[3], buf);
    start = mono_ms();
    while (!exists(argv[4]) && mono_ms() - start < 8000) {
        sleep_ms(5);
    }
    sqlite3_finalize(stmt);
    sql_exec(db, "COMMIT");
    (void)sqlite3_close_v2(db);
    return 0;
}

static int cmd_writer_once(int argc, char **argv)
{
    sqlite3 *db;
    sqlite3_stmt *q = NULL;
    sqlite3_stmt *stmt = NULL;
    sqlite3_int64 max_id = 0;
    unsigned char payload[64];
    int rows;
    int i;
    int rc;

    if (argc != 4) {
        die("args writer_once DB ROWS");
    }
    rows = atoi(argv[3]);
    if (rows < 1) {
        die("bad row count");
    }
    db = open_db(argv[2], SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
    sqlite3_busy_timeout(db, 0);
    sql_exec(db, "PRAGMA synchronous=NORMAL");
    sql_exec(db, "PRAGMA wal_autocheckpoint=0");
    sql_exec(db, "BEGIN");
    rc = sqlite3_prepare_v2(db, "SELECT coalesce(max(id),0) FROM t", -1, &q, NULL);
    if (rc != SQLITE_OK) {
        sqlite_die(db, rc, "prepare max id");
    }
    rc = sqlite3_step(q);
    if (rc != SQLITE_ROW) {
        sqlite_die(db, rc, "step max id");
    }
    max_id = sqlite3_column_int64(q, 0);
    sqlite3_finalize(q);
    memset(payload, 0x44, sizeof(payload));
    rc = sqlite3_prepare_v2(db, "INSERT INTO t(id, payload) VALUES(?, ?)",
                            -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        sqlite_die(db, rc, "prepare insert");
    }
    for (i = 1; i <= rows; i++) {
        sqlite3_reset(stmt);
        sqlite3_clear_bindings(stmt);
        sqlite3_bind_int64(stmt, 1, max_id + i);
        sqlite3_bind_blob(stmt, 2, payload, sizeof(payload), SQLITE_STATIC);
        rc = sqlite3_step(stmt);
        if (rc != SQLITE_DONE) {
            sqlite_die(db, rc, "insert step");
        }
    }
    sqlite3_finalize(stmt);
    sql_exec(db, "COMMIT");
    _exit(0);
}

static int parse_spec(const char *text, struct lockspec *out)
{
    char buf[128];
    char *p;
    char *q;
    long offset;
    long length;

    if (strlen(text) >= sizeof(buf)) {
        return -1;
    }
    strcpy(buf, text);
    p = strchr(buf, ':');
    if (p == NULL) {
        return -1;
    }
    *p = '\0';
    q = strchr(p + 1, ':');
    if (q == NULL) {
        return -1;
    }
    *q = '\0';
    offset = strtol(buf, NULL, 10);
    length = strtol(p + 1, NULL, 10);
    if (offset < 0 || length < 0) {
        return -1;
    }
    if (strcmp(q + 1, "shared") == 0) {
        out->shared = 1;
    } else if (strcmp(q + 1, "excl") == 0) {
        out->shared = 0;
    } else {
        return -1;
    }
    out->offset = (off_t)offset;
    out->length = (off_t)length;
    return 0;
}

static int acquire_lock_spec(int fd, const struct lockspec *spec, int timeout_ms)
{
    struct flock f;
    int64_t start = mono_ms();
    memset(&f, 0, sizeof(f));
    f.l_type = spec->shared ? F_RDLCK : F_WRLCK;
    f.l_whence = SEEK_SET;
    f.l_start = spec->offset;
    f.l_len = spec->length;
    for (;;) {
        if (fcntl(fd, F_SETLK, &f) == 0) {
            return 0;
        }
        if (errno != EACCES && errno != EAGAIN) {
            return -1;
        }
        if (mono_ms() - start >= timeout_ms) {
            errno = EACCES;
            return -1;
        }
        sleep_ms(1);
    }
}

static int cmd_lock_hold(int argc, char **argv)
{
    int fd;
    int timeout_ms;
    int nspec;
    int i;
    int64_t start;
    struct lockspec specs[16];

    if (argc < 7) {
        die("args lock_hold SHM READY RELEASE TIMEOUT_MS SPEC...");
    }
    timeout_ms = atoi(argv[5]);
    nspec = argc - 6;
    if (nspec < 1 || nspec > (int)(sizeof(specs) / sizeof(specs[0]))) {
        die("bad lock spec count");
    }
    for (i = 0; i < nspec; i++) {
        if (parse_spec(argv[6 + i], &specs[i]) != 0) {
            die("bad lock spec");
        }
    }
    fd = open(argv[2], O_RDWR);
    if (fd < 0) {
        write_file(argv[3], "error=open\n");
        die_errno("open shm");
    }
    for (i = 0; i < nspec; i++) {
        if (acquire_lock_spec(fd, &specs[i], timeout_ms) != 0) {
            char buf[160];
            snprintf(buf, sizeof(buf), "error=lock %s\n", argv[6 + i]);
            (void)close(fd);
            write_file(argv[3], buf);
            return 1;
        }
    }
    write_file(argv[3], "ready\n");
    start = mono_ms();
    while (!exists(argv[4]) && mono_ms() - start < timeout_ms) {
        sleep_ms(2);
    }
    (void)close(fd);
    return 0;
}

static int cmd_lock_try(int argc, char **argv)
{
    const char *mode;
    struct lockspec spec;
    struct flock f;
    int fd;
    int res;
    int err;

    if (argc != 6) {
        die("args lock_try SHM OFFSET LEN SHARED|EXCL");
    }
    mode = argv[5];
    if (strcmp(mode, "shared") == 0) {
        spec.shared = 1;
    } else if (strcmp(mode, "excl") == 0) {
        spec.shared = 0;
    } else {
        die("bad lock mode");
    }
    spec.offset = (off_t)strtol(argv[3], NULL, 10);
    spec.length = (off_t)strtol(argv[4], NULL, 10);
    fd = open(argv[2], O_RDWR);
    if (fd < 0) {
        die_errno("open shm");
    }
    memset(&f, 0, sizeof(f));
    f.l_type = spec.shared ? F_RDLCK : F_WRLCK;
    f.l_whence = SEEK_SET;
    f.l_start = spec.offset;
    f.l_len = spec.length;
    res = fcntl(fd, F_SETLK, &f);
    err = errno;
    (void)close(fd);
    if (res == 0) {
        printf("acquired\n");
        fflush(stdout);
        return 0;
    }
    if (err == EACCES || err == EAGAIN) {
        printf("busy\n");
        fflush(stdout);
        return 1;
    }
    printf("error errno=%d\n", err);
    fflush(stdout);
    return 2;
}

static int cmd_map_grow_probe(int argc, char **argv)
{
    const char *shm;
    const char *ready;
    const char *release;
    const char *summary;
    int fd;
    struct stat st;
    size_t rsz = 32768;
    unsigned char *r0;
    unsigned char *r1;
    unsigned char b0;
    unsigned char b0_last;
    unsigned char r0_after;
    unsigned char r0_last_after;
    unsigned char last;
    int64_t start;
    int ok;
    char buf[256];

    if (argc != 6) {
        die("args map_grow_probe SHM READY RELEASE SUMMARY");
    }
    shm = argv[2];
    ready = argv[3];
    release = argv[4];
    summary = argv[5];
    fd = open(shm, O_RDWR);
    if (fd < 0) {
        die_errno("open shm");
    }
    if (fstat(fd, &st) != 0) {
        die_errno("fstat");
    }
    if (st.st_size < (off_t)rsz) {
        die("shm smaller than 32 KiB region");
    }
    r0 = (unsigned char *)mmap(NULL, rsz, PROT_READ | PROT_WRITE,
                               MAP_SHARED, fd, 0);
    if (r0 == MAP_FAILED) {
        die_errno("mmap region0");
    }
    b0 = r0[0];
    b0_last = r0[rsz - 1];
    write_file(ready, "ready\n");
    start = mono_ms();
    while (!exists(release) && mono_ms() - start < 8000) {
        sleep_ms(2);
    }
    if (fstat(fd, &st) != 0) {
        die_errno("fstat2");
    }
    if (st.st_size < 65536) {
        write_file(summary, "error=size_too_small\n");
        munmap(r0, rsz);
        (void)close(fd);
        return 1;
    }
    r1 = (unsigned char *)mmap(NULL, rsz, PROT_READ | PROT_WRITE,
                               MAP_SHARED, fd, 32768);
    if (r1 == MAP_FAILED) {
        write_file(summary, "error=mmap_region1\n");
        munmap(r0, rsz);
        (void)close(fd);
        return 1;
    }
    last = r1[rsz - 1];
    r0_after = r0[0];
    r0_last_after = r0[rsz - 1];
    ok = (b0 == r0_after && b0_last == r0_last_after && last == 0x5a);
    snprintf(buf, sizeof(buf),
             "size=%lld region0_0=%u region0_last=%u region1_last=%u ok=%d\n",
             (long long)st.st_size,
             (unsigned)b0,
             (unsigned)b0_last,
             (unsigned)last,
             ok);
    write_file(summary, buf);
    munmap(r1, rsz);
    munmap(r0, rsz);
    (void)close(fd);
    return ok ? 0 : 1;
}

static volatile unsigned char sigbus_sink;

static int cmd_sigbus_probe(int argc, char **argv)
{
    const char *shm;
    const char *mode;
    const char *summary;
    pid_t pid;
    int status = 0;
    int signalled;
    int sig;
    int exited;
    char buf[256];

    if (argc != 5) {
        die("args sigbus_probe SHM MODE SUMMARY");
    }
    shm = argv[2];
    mode = argv[3];
    summary = argv[4];
    pid = fork();
    if (pid < 0) {
        die_errno("fork");
    }
    if (pid == 0) {
        int fd = open(shm, O_RDWR);
        volatile unsigned char *m;
        if (fd < 0) {
            _exit(100);
        }
        m = (volatile unsigned char *)mmap(NULL, 65536,
                                           PROT_READ | PROT_WRITE,
                                           MAP_SHARED, fd, 0);
        if (m == MAP_FAILED) {
            _exit(101);
        }
        if (strcmp(mode, "truncate") == 0) {
            if (ftruncate(fd, 3) != 0) {
                _exit(102);
            }
            sigbus_sink = m[32768];
        } else if (strcmp(mode, "map_past_eof") == 0) {
            sigbus_sink = m[65535];
        } else {
            _exit(103);
        }
        _exit(0);
    }
    if (waitpid(pid, &status, 0) < 0) {
        die_errno("waitpid");
    }
    signalled = WIFSIGNALED(status);
    sig = signalled ? WTERMSIG(status) : 0;
    exited = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    snprintf(buf, sizeof(buf),
             "mode=%s exit=%d signalled=%d signal=%d sigbus=%d\n",
             mode,
             exited,
             signalled,
             sig,
             (signalled && sig == SIGBUS) ? 1 : 0);
    write_file(summary, buf);
    return (signalled && sig == SIGBUS) ? 0 : 1;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        die("missing subcommand");
    }
    if (strcmp(argv[1], "version") == 0) {
        return cmd_version();
    }
    if (strcmp(argv[1], "writer") == 0) {
        return cmd_writer(argc, argv);
    }
    if (strcmp(argv[1], "prepare") == 0) {
        return cmd_prepare(argc, argv);
    }
    if (strcmp(argv[1], "reader") == 0) {
        return cmd_reader(argc, argv);
    }
    if (strcmp(argv[1], "checkpoint") == 0) {
        return cmd_checkpoint(argc, argv);
    }
    if (strcmp(argv[1], "integrity") == 0) {
        return cmd_integrity(argc, argv);
    }
    if (strcmp(argv[1], "reader_hold") == 0) {
        return cmd_reader_hold(argc, argv);
    }
    if (strcmp(argv[1], "writer_once") == 0) {
        return cmd_writer_once(argc, argv);
    }
    if (strcmp(argv[1], "lock_hold") == 0) {
        return cmd_lock_hold(argc, argv);
    }
    if (strcmp(argv[1], "lock_try") == 0) {
        return cmd_lock_try(argc, argv);
    }
    if (strcmp(argv[1], "map_grow_probe") == 0) {
        return cmd_map_grow_probe(argc, argv);
    }
    if (strcmp(argv[1], "sigbus_probe") == 0) {
        return cmd_sigbus_probe(argc, argv);
    }
    die("unknown subcommand");
    return 1;
}
