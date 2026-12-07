/*
 * tmr_proxy status device: /dev/tmr/<group>/status. PLAN.md section 2.8.
 *
 * A small resource manager on the standard iofunc layer, so that a shell,
 * a test script or a dashboard can read the group's state with nothing but
 * open() and read():
 *
 *     cat /dev/tmr/counter/status
 *
 * The text is "key=value" lines: the group's mode and configuration, every
 * counter, the step of a resync that is going on, and for each replica slot
 * its state, generation, pid and name.
 *
 * It runs in its own thread with its own channel and never touches the
 * voter's state. The voter copies what is to be shown into g.pub after every
 * event (status_publish), under a priority-inheritance mutex; this thread
 * copies it out again under the same mutex and formats the text from its own
 * copy. So, however slow or low in priority a reader is, this thread holds
 * the mutex for one copy of a small structure at a time.
 *
 * One open file sees one consistent picture: the text is made when a read
 * starts at offset 0 and kept with the open file (an extended OCB), so the
 * later reads of the same "cat" continue the same text. Seeking back to 0
 * and reading again gives a fresh one.
 *
 * The status file is read-only.
 *
 * Next to it is the operator's file, /dev/tmr/<group>/ctl, write-only and
 * for root (mode 0200). One command per write:
 *
 *     echo reset > /dev/tmr/counter/ctl
 *     echo "restart 1" > /dev/tmr/counter/ctl
 *     echo "program 1 /path/to/new_program" > /dev/tmr/counter/ctl
 *
 * This thread only reads the command and checks that it is one. It then
 * sends it to the voter as a pulse, so that the voter stays the only thread
 * that changes the group. A write therefore succeeds when the command was
 * understood and handed over; whether the voter carried it out or refused
 * it, because the group was not in a state for it, is in the proxy's log
 * ("operator: ...") and in the counters ctl_accepted and ctl_refused. A
 * write that is not a command fails with EINVAL and reaches nobody.
 */
struct status_ocb;
#define IOFUNC_OCB_T struct status_ocb
#include <sys/iofunc.h>
#include <sys/dispatch.h>

#include "proxy.h"

#include <errno.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define STATUS_TEXT_MAX 4096u

/* An open file: the library's part, which must come first, and the text this open file is reading. */
struct status_ocb {
    iofunc_ocb_t hdr;
    size_t       len;
    char         text[STATUS_TEXT_MAX];
};

static dispatch_t            *dpp;
static resmgr_connect_funcs_t connect_funcs;
static resmgr_io_funcs_t      io_funcs;
static iofunc_attr_t          attr;
static iofunc_attr_t          ctl_attr;
static iofunc_mount_t         status_mount;

#define CTL_TEXT_MAX (32u + TMR_PROGRAM_MAX) /* longer than any command */

void status_publish(void)
{
    (void)pthread_mutex_lock(&g.pub_mtx);
    g.pub.mode = voter_mode();
    g.pub.reforming = g.reforming;
    g.pub.contract = g.contract;
    g.pub.resync_step = resync_step();
    g.pub.resync_slot = resync_slot();
    g.pub.next_seq = g.next_seq;
    g.pub.stats = g.stats;
    for (int i = 0; i < TMR_SLOTS; i++) {
        const replica_t *rp = &g.replica[i];
        bool process = rp->lc.state != LC_DOWN && rp->lc.state != LC_FAILED && !rp->reaped;

        g.pub.replica[i].state = rp->lc.state;
        g.pub.replica[i].gen = rp->gen;
        g.pub.replica[i].pid = process ? rp->pid : 0;
        g.pub.replica[i].attempts = rp->lc.attempts;
        g.pub.replica[i].starts = rp->starts;
        g.pub.replica[i].agreed = rp->agreed;
    }
    (void)pthread_mutex_unlock(&g.pub_mtx);
}

static void add(char *buf, size_t *len, const char *fmt, ...) __attribute__((format(printf, 3, 4)));

static void add(char *buf, size_t *len, const char *fmt, ...)
{
    va_list ap;
    int n;

    if (*len >= STATUS_TEXT_MAX) {
        return;
    }
    va_start(ap, fmt);
    n = vsnprintf(buf + *len, STATUS_TEXT_MAX - *len, fmt, ap);
    va_end(ap);
    if (n > 0) {
        *len += (size_t)n < STATUS_TEXT_MAX - *len ? (size_t)n : STATUS_TEXT_MAX - *len - 1u;
    }
}

/* Writes the status text into buf (STATUS_TEXT_MAX bytes) and returns its length. */
static size_t format_status(char *buf)
{
    status_pub_t s;
    size_t len = 0;

    (void)pthread_mutex_lock(&g.pub_mtx);
    s = g.pub;
    (void)pthread_mutex_unlock(&g.pub_mtx);

#define COUNTER(name) add(buf, &len, #name "=%llu\n", (unsigned long long)s.stats.name)
    add(buf, &len, "group=%s\n", g.service);
    add(buf, &len, "mode=%s\n", tmr_mode_name(s.mode));
    add(buf, &len, "restart=%s\n", tmr_restart_name(g.restart));
    add(buf, &len, "state_contract=%s\n", tmr_contract_name(s.contract));
    add(buf, &len, "deadline_ms=%u\n", g.deadline_ms);
    add(buf, &len, "start_ms=%u\n", g.start_ms);
    add(buf, &len, "resync_ms=%u\n", g.resync_ms);
    add(buf, &len, "scrub_every=%u\n", g.scrub_every);
    add(buf, &len, "restart_budget=%u\n", g.restart_budget);
    add(buf, &len, "supervisor_prio=%d\n", g.supervisor_prio);
    add(buf, &len, "replica_prio=%d\n", g.replica_prio);
    add(buf, &len, "sequenced=%llu\n", (unsigned long long)s.next_seq);
    COUNTER(received);
    COUNTER(voted);
    COUNTER(no_majority);
    COUNTER(refused);
    COUNTER(rejected);
    COUNTER(faults_detected);
    COUNTER(faults_masked);
    COUNTER(detect_crash);
    COUNTER(detect_timeout);
    COUNTER(detect_mismatch);
    COUNTER(suspects);
    COUNTER(pulses_dropped);
    COUNTER(unblock_ignored);
    COUNTER(starts);
    COUNTER(restarts);
    COUNTER(starts_failed);
    COUNTER(replicas_failed);
    COUNTER(resyncs_started);
    COUNTER(resyncs_completed);
    COUNTER(resyncs_aborted);
    COUNTER(snapshot_mismatch);
    COUNTER(detect_scrub);
    COUNTER(scrubs_started);
    COUNTER(scrubs_completed);
    COUNTER(scrubs_aborted);
    COUNTER(scrub_mismatch);
    COUNTER(ctl_accepted);
    COUNTER(ctl_refused);
    COUNTER(operator_restarts);
    COUNTER(group_resets);
#undef COUNTER
    add(buf, &len, "reset_in_progress=%d\n", s.reforming ? 1 : 0);
    add(buf, &len, "resync_step=%s\n", resync_step_name(s.resync_step));
    add(buf, &len, "resync_slot=%d\n", s.resync_slot);
    for (int i = 0; i < TMR_SLOTS; i++) {
        char name[TMR_NAME_MAX] = "";

        if (s.replica[i].gen != 0) {
            tmr_replica_name(name, sizeof name, i, s.replica[i].gen);
        }
        add(buf, &len, "replica.%d.state=%s\n", i, lc_state_name(s.replica[i].state));
        add(buf, &len, "replica.%d.gen=%u\n", i, (unsigned)s.replica[i].gen);
        add(buf, &len, "replica.%d.pid=%d\n", i, (int)s.replica[i].pid);
        add(buf, &len, "replica.%d.name=%s\n", i, name);
        add(buf, &len, "replica.%d.starts=%llu\n", i, (unsigned long long)s.replica[i].starts);
        add(buf, &len, "replica.%d.attempts=%u\n", i, s.replica[i].attempts);
        add(buf, &len, "replica.%d.agreed=%llu\n", i, (unsigned long long)s.replica[i].agreed);
    }
    /*
     * The program a slot's next generation is started from, for a slot the operator has named one for and
     * for no other: the file has the lines it always had until "program <slot> <path>" is used.
     */
    for (int i = 0; i < TMR_SLOTS; i++) {
        char program[TMR_PROGRAM_MAX];

        (void)pthread_mutex_lock(&g.replica[i].mtx);
        memcpy(program, g.replica[i].program, sizeof program);
        (void)pthread_mutex_unlock(&g.replica[i].mtx);
        if (program[0] != '\0') {
            add(buf, &len, "replica.%d.program=%s\n", i, program);
        }
    }
    /* The lines of -k <record>, with that option and not without it (keep.c). */
    if (len < STATUS_TEXT_MAX) {
        len += keep_status(buf + len, STATUS_TEXT_MAX - len);
    }
    if (g.test_hooks && len < STATUS_TEXT_MAX) {
        len += (size_t)snprintf(buf + len, STATUS_TEXT_MAX - len, "test_hooks=1\n"); /* -X, and not without it */
    }
    return len;
}

static IOFUNC_OCB_T *ocb_calloc(resmgr_context_t *ctp, IOFUNC_ATTR_T *a)
{
    (void)ctp;
    (void)a;
    return calloc(1, sizeof(struct status_ocb));
}

static void ocb_free(IOFUNC_OCB_T *ocb)
{
    free(ocb);
}

static iofunc_funcs_t ocb_funcs = { .nfuncs = _IOFUNC_NFUNCS, .ocb_calloc = ocb_calloc, .ocb_free = ocb_free };

/*
 * The status is read-only: an open for writing is refused, for root as for
 * anyone. The ctl file is write-only in the same way: there is nothing in it
 * to read.
 */
static int io_open(resmgr_context_t *ctp, io_open_t *msg, RESMGR_HANDLE_T *handle, void *extra)
{
    if ((msg->connect.ioflag & (handle == &ctl_attr ? _IO_FLAG_RD : _IO_FLAG_WR)) != 0) {
        return EACCES;
    }
    return iofunc_open_default(ctp, msg, handle, extra);
}

/*
 * Reads one command from text: "reset", "restart <slot>" or "program <slot>
 * <path>". Blanks and a newline at the end are allowed.
 * Returns the value for the voter's pulse (tmr_op()), or -1 if the
 * text is not a command. For "program" it copies the path to path
 * (TMR_PROGRAM_MAX bytes), which must be absolute and must fit.
 */
static long parse_command(const char *text, size_t len, char *path)
{
    char word[CTL_TEXT_MAX];
    size_t n = 0;

    while (len > 0 && (text[len - 1] == '\n' || text[len - 1] == '\r' || text[len - 1] == ' ' || text[len - 1] == '\t')) {
        len--;
    }
    if (len == 0 || len >= sizeof word) {
        return -1;
    }
    for (; n < len; n++) {
        if (text[n] == '\0' || text[n] == '\n') {
            return -1; /* one command per write */
        }
        word[n] = text[n];
    }
    word[n] = '\0';
    if (strcmp(word, "reset") == 0) {
        return tmr_op(TMR_OP_RESET, 0);
    }
    if (strncmp(word, "restart ", 8) == 0 && word[8] >= '0' && word[8] < '0' + TMR_SLOTS && word[9] == '\0') {
        return tmr_op(TMR_OP_RESTART, word[8] - '0');
    }
    if (strncmp(word, "program ", 8) == 0 && word[8] >= '0' && word[8] < '0' + TMR_SLOTS && word[9] == ' '
        && word[10] == '/' && strlen(word + 10) < TMR_PROGRAM_MAX) {
        memcpy(path, word + 10, strlen(word + 10) + 1u);
        return tmr_op(TMR_OP_PROGRAM, word[8] - '0');
    }
    return -1;
}

/*
 * "program <slot> <path>": the path must name a file that can be run, or the write fails with the reason
 * and nobody is told. The path is then left for the voter, which decides whether the group is in a state
 * for the command. Returns EOK, or the error the write fails with.
 */
static int leave_program(int slot, const char *path)
{
    struct stat st;

    if (stat(path, &st) == -1) {
        return errno;
    }
    if (!S_ISREG(st.st_mode)) {
        return EACCES;
    }
    if (access(path, X_OK) == -1) {
        return errno;
    }
    (void)pthread_mutex_lock(&g.pub_mtx);
    if (g.program_waiting[slot]) {
        (void)pthread_mutex_unlock(&g.pub_mtx);
        return EBUSY; /* the voter has not taken the one before */
    }
    memcpy(g.program_asked[slot], path, strlen(path) + 1u);
    g.program_waiting[slot] = true;
    (void)pthread_mutex_unlock(&g.pub_mtx);
    return EOK;
}

/* A write to the ctl file: one command for the voter. */
static int io_write(resmgr_context_t *ctp, io_write_t *msg, RESMGR_OCB_T *ocb)
{
    char text[CTL_TEXT_MAX];
    char path[TMR_PROGRAM_MAX];
    size_t nbytes;
    long op;
    int status = iofunc_write_verify(ctp, msg, &ocb->hdr, NULL);

    if (status != EOK) {
        return status;
    }
    if (ocb->hdr.attr != &ctl_attr) {
        return EBADF;
    }
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) {
        return ENOSYS;
    }
    nbytes = (size_t)_IO_WRITE_GET_NBYTES(msg);
    if (nbytes == 0) {
        _IO_SET_WRITE_NBYTES(ctp, 0);
        return _RESMGR_NPARTS(0);
    }
    if (nbytes > sizeof text) {
        return EINVAL; /* no command is that long */
    }
    if (resmgr_msgget(ctp, text, nbytes, sizeof msg->i) != (ssize_t)nbytes) {
        return EBADMSG;
    }
    op = parse_command(text, nbytes, path);
    if (op == -1) {
        return EINVAL;
    }
    if ((op & 0xFF) == TMR_OP_PROGRAM) {
        status = leave_program((int)((op >> 8) & 0xFF), path);
        if (status != EOK) {
            return status;
        }
    }
    /* Sent at the supervisor priority, like a deadline's pulse, above the clients' priority. */
    if (MsgSendPulse(g.self_coid, g.supervisor_prio, TMR_PULSE_OPERATOR, op) == -1) {
        status = errno;
        if ((op & 0xFF) == TMR_OP_PROGRAM) {
            (void)pthread_mutex_lock(&g.pub_mtx);
            g.program_waiting[(op >> 8) & 0xFF] = false;
            (void)pthread_mutex_unlock(&g.pub_mtx);
        }
        return status;
    }
    _IO_SET_WRITE_NBYTES(ctp, (long)nbytes);
    ocb->hdr.attr->flags |= IOFUNC_ATTR_MTIME | IOFUNC_ATTR_CTIME;
    return _RESMGR_NPARTS(0);
}

static int io_read(resmgr_context_t *ctp, io_read_t *msg, RESMGR_OCB_T *ocb)
{
    size_t off;
    size_t left;
    size_t want;
    int status = iofunc_read_verify(ctp, msg, &ocb->hdr, NULL);

    if (status != EOK) {
        return status;
    }
    if (ocb->hdr.attr != &attr) {
        return EBADF;
    }
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) {
        return ENOSYS;
    }
    if (ocb->hdr.offset == 0) {
        /* A read from the start: take a fresh picture for this open file. */
        ocb->len = format_status(ocb->text);
    }
    off = (uint64_t)ocb->hdr.offset < ocb->len ? (size_t)ocb->hdr.offset : ocb->len;
    left = ocb->len - off;
    want = _IO_READ_GET_NBYTES(msg) < left ? (size_t)_IO_READ_GET_NBYTES(msg) : left;
    _IO_SET_READ_NBYTES(ctp, (long)want);
    if (want == 0) {
        return _RESMGR_NPARTS(0);
    }
    SETIOV(ctp->iov, ocb->text + off, want);
    ocb->hdr.offset += (off_t)want;
    ocb->hdr.attr->flags |= IOFUNC_ATTR_ATIME;
    return _RESMGR_NPARTS(1);
}

static void *status_main(void *arg)
{
    resmgr_context_t *ctp;
    sigset_t all;

    (void)arg;
    (void)sigfillset(&all);
    (void)pthread_sigmask(SIG_BLOCK, &all, NULL);
    (void)pthread_setname_np(pthread_self(), "status");

    ctp = resmgr_context_alloc(dpp);
    if (ctp == NULL) {
        tmr_log("status device: resmgr_context_alloc: %s; the device will not answer", strerror(errno));
        return NULL;
    }
    for (;;) {
        if (resmgr_block(ctp) == NULL) {
            if (errno == EINTR) {
                continue;
            }
            tmr_log("status device: resmgr_block: %s; the device will not answer", strerror(errno));
            return NULL;
        }
        (void)resmgr_handler(ctp);
    }
}

/*
 * Registers the device and starts its thread. The proxy is of no use to its
 * tests and tools without it, so a failure here ends the proxy.
 */
void status_start(void)
{
    resmgr_attr_t rattr;
    pthread_t thread;
    char path[TMR_NAME_MAX + 32];
    int rc;

    dpp = dispatch_create();
    if (dpp == NULL) {
        tmr_fatal("status device: dispatch_create: %s", strerror(errno));
    }
    memset(&rattr, 0, sizeof rattr);
    rattr.nparts_max = 1;
    rattr.msg_max_size = 2048;

    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs, _RESMGR_IO_NFUNCS, &io_funcs);
    connect_funcs.open = io_open;
    io_funcs.read = io_read;
    io_funcs.read64 = io_read;
    io_funcs.write = io_write;
    io_funcs.write64 = io_write;

    /* A regular file that anyone may read. Its open files are status_ocb, made and freed by the two functions above. */
    if (iofunc_mount_init(&status_mount, sizeof status_mount) != EOK) {
        tmr_fatal("status device: iofunc_mount_init failed");
    }
    status_mount.funcs = &ocb_funcs;
    iofunc_attr_init(&attr, S_IFREG | 0444, NULL, NULL);
    attr.mount = &status_mount;

    snprintf(path, sizeof path, "/dev/tmr/%s/status", g.service);
    if (resmgr_attach(dpp, &rattr, path, _FTYPE_ANY, 0, &connect_funcs, &io_funcs, &attr) == -1) {
        tmr_fatal("status device: resmgr_attach(%s): %s", path, strerror(errno));
    }
    /*
     * The operator's file: write-only, for root. The same thread serves both. The proxy's user is the
     * replicas' too, so the owner is set to root and the mode gives the service's user nothing: no replica
     * is to command the group (S27 part 2 checks it).
     */
    iofunc_attr_init(&ctl_attr, S_IFREG | 0200, NULL, NULL);
    ctl_attr.uid = 0;
    ctl_attr.gid = 0;
    ctl_attr.mount = &status_mount;
    snprintf(path, sizeof path, "/dev/tmr/%s/ctl", g.service);
    if (resmgr_attach(dpp, &rattr, path, _FTYPE_ANY, 0, &connect_funcs, &io_funcs, &ctl_attr) == -1) {
        tmr_fatal("status device: resmgr_attach(%s): %s", path, strerror(errno));
    }
    snprintf(path, sizeof path, "/dev/tmr/%s/status", g.service);
    rc = pthread_create(&thread, NULL, status_main, NULL);
    if (rc != 0) {
        tmr_fatal("status device: pthread_create: %s", strerror(rc));
    }
    tmr_log("status device: %s", path);
}
