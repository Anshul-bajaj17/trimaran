/*
 * The record a proxy keeps when it runs with -k (PLAN.md 13.13, 6.17.2): what must outlive the proxy's
 * process so that a proxy started after it can take the service's state over, or must refuse to.
 *
 * It is a few lines of text that name the service, with a number and a checksum, and it is kept as two copies that are written
 * in turn. A proxy that is killed in the middle of a write is expected to leave at most the copy it was
 * writing torn, and the other, older one whole. Whoever reads takes the copy with the higher number among those whose checksum holds.
 *
 * Pure C11 with no QNX headers: what a copy holds and which copy counts are tested on the build host
 * (tests/host/test_record.c). Reading and writing the file is the proxy's (src/proxy/keep.c).
 */
#ifndef TMR_RECORD_H
#define TMR_RECORD_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define TK_SLOTS       3
#define TK_RECORD_COPY 512u /* bytes of one copy in the file; the two copies are at offsets 0 and 512 */
#define TK_REASON_MAX  40
#define TK_SERVICE_MAX 97 /* a service name of up to 96 characters: letters, digits and . _ / - */

typedef enum {
    TK_NONE = 0,  /* no record: no group was ever formed with this file */
    TK_FORMING,   /* a group is being formed and has served nothing: there is no state to take over */
    TK_SERVING,   /* the group serves: its replicas hold the service's state */
    TK_TAKEOVER,  /* a proxy has begun to take the state over into new replicas and has not finished */
    TK_SAFE_STOP, /* fewer than two replicas could be trusted. Stays until an operator's reset */
    TK_ENDED,     /* the proxy was ended on purpose and stopped its replicas: nothing is left */
    TK_PHASE_COUNT
} tk_phase_t;

typedef struct {
    char       service[TK_SERVICE_MAX]; /* the group this record is of: the name its proxy serves under */
    uint64_t   seq;                    /* the number of this copy: one more with every write */
    tk_phase_t phase;
    char       reason[TK_REASON_MAX];  /* SAFE_STOP: why. Letters, digits and '_' */
    unsigned   starts;                 /* proxies started for this group since a request was last decided */
    unsigned   owners;                 /* bit i: the replica of slot i holds the state (it is in the voting set) */
    uint64_t   digest;                 /* TAKEOVER: the digest two survivors agreed on */
    uint32_t   gen[TK_SLOTS];          /* the highest generation ordered for each slot */
    int32_t    pid[TK_SLOTS];          /* that generation's process, 0 if none is known */
    uint32_t   old_gen[TK_SLOTS];      /* TAKEOVER, and SERVING until they are gone: the replicas the */
    int32_t    old_pid[TK_SLOTS];      /* state is being taken from. 0: none in that slot */
} tk_record_t;

const char *tk_phase_name(tk_phase_t phase);

/* True if a record can name this service: 1 to 96 characters, each a letter, a digit or one of . _ / - */
bool tk_service_ok(const char *service);

/*
 * Writes one copy into buf: text, then zero bytes to the end. Returns the length of the text; 0, and a copy
 * that is no record, if the record names no service or one that tk_service_ok() does not take.
 */
size_t tk_record_encode(const tk_record_t *rec, char buf[TK_RECORD_COPY]);

/* Reads one copy. False if it is not a whole copy with a checksum that holds; *rec is then untouched. */
bool tk_record_decode(const char buf[TK_RECORD_COPY], tk_record_t *rec);

/*
 * Of the two copies of a file, the one that counts: the valid one with the higher number. Returns 0 or 1,
 * the copy it took, and fills *rec; or -1 if neither is valid, and *rec is then a record with phase TK_NONE.
 */
int tk_record_pick(const char a[TK_RECORD_COPY], const char b[TK_RECORD_COPY], tk_record_t *rec);

#endif
