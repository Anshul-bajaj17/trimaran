#!/usr/bin/env python3
"""Makes the patches of tests/mutations/ again from the code as it is now.

    python3 tests/mutations/make-patches.py

A patch stops applying when the lines around its change are edited; "make
mutation-test" then says DOES NOT APPLY. Each defect is therefore also kept
here, as a list of replacements (file, text as it is, text with the defect).
Every "text as it is" must occur exactly once in its file; if one does not,
the script stops and names it, and the defect has to be looked at by a
person: the code it was aimed at has changed.

Writes one <name>.patch per defect into this directory and prints how many
lines each changes. It changes nothing else, and it does not run anything:
the tests aimed at each defect are named in MANIFEST.
"""
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))

RESYNC = 'src/proxy/resync.c'
KEEP = 'src/proxy/keep.c'
LIBRARY = 'src/libreplica/tmr_replica.c'
CROSSCHECK = "    if (a_ok && b_ok && a == b && memcmp(d->ctl_reply, e->ctl_reply, (size_t)a) == 0) {\n"
LIMITS = ("    bool a_ok = a >= 0 && a <= (long)TMR_STATE_MAX;\n"
          "    bool b_ok = b >= 0 && b <= (long)TMR_STATE_MAX;\n")
DEADLINE = "deadline_now() + (uint64_t)g.resync_ms * 1000000u;\n"

# name -> [(file, text as it is, text with the defect), ...]
DEFECTS = {
    'd01-crosscheck-skipped': [
        (RESYNC,
         "    ctl_send(&g.replica[rs.donor[0]], TMR_CTL_GET_STATE, NULL, 0);\n"
         "    ctl_send(&g.replica[rs.donor[1]], TMR_CTL_GET_STATE, NULL, 0);\n",
         "    ctl_send(&g.replica[rs.donor[0]], TMR_CTL_GET_STATE, NULL, 0);\n"),
        (RESYNC, CROSSCHECK, "    if (a_ok) {\n"),
    ],
    'd02-verify-no-compare': [
        (RESYNC,
         "        } else if (rc < 0 || (size_t)rc != rs.len\n"
         "                   || memcmp(rp->ctl_reply, g.replica[rs.donor[0]].ctl_reply, rs.len) != 0) {\n",
         "        } else if (rc < 0) {\n"),
    ],
    'd03-admit-one-in-snapshot': [
        (RESYNC, "} rs;\n",
         "} rs;\n\nstatic bool admit_one; /* DEFECT: one client request may be taken during the snapshot */\n\n"
         "void resync_admitted(void)\n{\n    admit_one = false;\n}\n"),
        (RESYNC, "bool resync_busy(void)\n{\n    return",
         "bool resync_busy(void)\n{\n    if (admit_one && rs.step == RESYNC_SNAPSHOT) {\n        return false;\n    }\n"
         "    return"),
        (RESYNC, "static void enter(int step)\n{\n    rs.step = step;\n",
         "static void enter(int step)\n{\n    if (step != RESYNC_SNAPSHOT) {\n        admit_one = false;\n    }\n"
         "    rs.step = step;\n"),
        (RESYNC, "    ctl_send(&g.replica[rs.donor[1]], TMR_CTL_GET_STATE, NULL, 0);\n}\n",
         "    ctl_send(&g.replica[rs.donor[1]], TMR_CTL_GET_STATE, NULL, 0);\n    admit_one = true;\n}\n"),
        ('src/proxy/proxy.h',
         "bool resync_busy(void);                /* intake must stay closed */\n",
         "bool resync_busy(void);                /* intake must stay closed */\n"
         "void resync_admitted(void);            /* DEFECT */\n"),
        ('src/proxy/voter.c', "    uint16_t type = 0;\n\n    g.stats.received++;\n",
         "    uint16_t type = 0;\n\n    resync_admitted();\n    g.stats.received++;\n"),
    ],
    'd04-crosscheck-prefix-only': [
        (RESYNC, CROSSCHECK,
         "    if (a_ok && b_ok && memcmp(d->ctl_reply, e->ctl_reply, (size_t)(a < b ? a : b)) == 0) {\n"),
    ],
    'd05-verify-ignores-length': [
        (RESYNC, "        } else if (rc < 0 || (size_t)rc != rs.len\n", "        } else if (rc < 0\n"),
    ],
    'd06-no-zero-fill': [
        ('src/proxy/worker.c', "                memset(rp->ctl_reply, 0, TMR_STATE_MAX);\n", ""),
    ],
    # D7 of the review removed the drain's deadline. The drain has none any more (finding F7), so that
    # defect cannot be planted. Its place is taken by its opposite: the deadline of the copy runs from the
    # cut again, so the time a drain took is charged to the two healthy replicas.
    'd07-deadline-from-cut': [
        (RESYNC, "    enter(RESYNC_SNAPSHOT);\n    rs.deadline_ns = " + DEADLINE, "    enter(RESYNC_SNAPSHOT);\n"),
        (RESYNC, "    rs.deadline_ns = 0;\n    rs.len = 0;\n", "    rs.deadline_ns = " + DEADLINE + "    rs.len = 0;\n"),
    ],
    'd08-limit-off-by-one': [
        (RESYNC, LIMITS,
         "    bool a_ok = a >= 0 && a < (long)TMR_STATE_MAX;\n    bool b_ok = b >= 0 && b < (long)TMR_STATE_MAX;\n"),
    ],
    'd09-failed-resync-free': [
        (RESYNC,
         "             resync_step_name(rs.step), why, tmr_mode_name(voter_mode()));\n    enter(RESYNC_IDLE);\n",
         "             resync_step_name(rs.step), why, tmr_mode_name(voter_mode()));\n"
         "    if (g.replica[slot].lc.attempts > 0) {\n"
         "        g.replica[slot].lc.attempts--; /* DEFECT: a failed resync is not counted */\n    }\n"
         "    enter(RESYNC_IDLE);\n"),
    ],
    'd10-late-donor-kept': [
        (RESYNC, "            voter_condemn(i, FAULT_TIMEOUT, \"get_state_timeout\");\n",
         "            lifecycle_fail_start(rs.slot, \"timeout\"); /* DEFECT: the late donor is kept */\n"),
    ],
    # The five below were added with the state scrub of stage 6 (S23).
    'd18-scrub-no-compare': [
        (RESYNC, "    return rs.rc[a] == 0 ? rs.digest[a] == rs.digest[b] : rs.err[a] == rs.err[b];\n",
         "    return true; /* DEFECT: the digests are not compared */\n"),
    ],
    'd19-scrub-no-drain': [
        (RESYNC, "    if (rs.step == RESYNC_SCRUB_DRAIN && voter_idle()) {\n", "    if (rs.step == RESYNC_SCRUB_DRAIN) {\n"),
    ],
    'd20-scrub-blames-majority': [
        (RESYNC, "            voter_condemn(odd, FAULT_SCRUB, \"scrub_digest\");\n",
         "            voter_condemn(a, FAULT_SCRUB, \"scrub_digest\"); /* DEFECT: one of the two that agree */\n"),
    ],
    'd21-scrub-intake-open': [
        (RESYNC, "bool resync_busy(void)\n{\n    return",
         "bool resync_busy(void)\n{\n    if (resync_scrubbing()) {\n"
         "        return false; /* DEFECT: requests are taken during a scrub */\n    }\n    return"),
    ],
    'd22-scrub-late-replica-kept': [
        (RESYNC, "            voter_condemn(i, FAULT_TIMEOUT, \"digest_timeout\");\n",
         "            ; /* DEFECT: a replica that is late with its digest is kept */\n"),
    ],
    # Number 11 was planned in the review and dropped, because no test had a state of 0 bytes. S14 part 5
    # and S17 part 2 have one now.
    'd11-empty-state-refused': [
        (RESYNC, LIMITS,
         "    bool a_ok = a > 0 && a <= (long)TMR_STATE_MAX;\n    bool b_ok = b > 0 && b <= (long)TMR_STATE_MAX;\n"),
    ],
    'd12-no-drain': [
        (RESYNC, "    if (rs.step == RESYNC_DRAIN && voter_idle()) {\n", "    if (rs.step == RESYNC_DRAIN) {\n"),
    ],
    'd13-lib-short-read': [
        ('src/libreplica/tmr_replica.c', "        if (got < 0 || (size_t)got != hdr.len) {\n",
         "        if (got < 0) {\n"),
    ],
    # The two below were added with the fixes that followed the review, one for each new rule.
    'd14-any-local-sender': [
        ('src/libreplica/tmr_replica.c',
         "    if (info.pid == proxy) {\n        if (proxy_type == 0) {\n",
         "    if (info.pid == proxy || info.nd == ND_LOCAL_NODE) {\n        if (proxy_type == 0) {\n"),
    ],
    # Added on 25 November 2026 with the rule that a control message comes from the parent only.
    'd16-bare-takes-any-ctl': [
        ('src/libreplica/tmr_replica.c',
         "    if (ctl || !ops->any_sender) {\n        int who = from_whom(rcvid);\n",
         "    if (!ops->any_sender) {\n        int who = from_whom(rcvid);\n"),
    ],
    # Added on 25 November 2026 with S21: the guard's clock runs while intake is open as well.
    'd17-guard-counts-idle': [
        ('src/proxy/voter.c', "    if (!g.serving || rq != NULL) {\n", "    if (!g.serving || (rq != NULL && g.deadline_ms == 0)) { /* DEFECT: open intake does not reset the clock */\n"),
    ],
    # Added on 25 November 2026 with the ctl file and S24.
    'd23-ctl-restart-in-duplex': [
        ('src/proxy/voter.c', "    if (healthy < TMR_SLOTS) {\n",
         "    if (healthy < 2u) { /* DEFECT: a healthy replica is taken out though only two are left */\n"),
    ],
    'd25-ctl-program-every-slot': [
        ('src/proxy/voter.c',
         "            (void)pthread_mutex_lock(&rp->mtx);\n"
         "            memcpy(rp->program, path, sizeof rp->program);\n"
         "            (void)pthread_mutex_unlock(&rp->mtx);\n",
         "            for (int i = 0; i < TMR_SLOTS; i++) { /* DEFECT: the program is set for every slot */\n"
         "                (void)pthread_mutex_lock(&g.replica[i].mtx);\n"
         "                memcpy(g.replica[i].program, path, sizeof g.replica[i].program);\n"
         "                (void)pthread_mutex_unlock(&g.replica[i].mtx);\n"
         "            }\n"
         "            (void)rp;\n"),
    ],
    'd26-ctl-program-any-state': [
        ('src/proxy/voter.c',
         "        refused = restart_refusal(slot, &failed);\n"
         "        if (refused == NULL) {\n"
         "            /* It starts nothing.",
         "        (void)restart_refusal(slot, &failed); /* DEFECT: the program is taken whatever state the group is in */\n"
         "        if (refused == NULL) {\n"
         "            /* It starts nothing."),
    ],
    'd24-ctl-reset-keeps-survivor': [
        ('src/proxy/voter.c',
         "                condemn(i, FAULT_OPERATOR, g.next_seq, \"operator_reset\"); /* those that are in the voting set */\n",
         "                ; /* DEFECT: a replica that is still in the voting set is kept, with the state it has */\n"),
        ('src/proxy/lifecycle.c', "        rp->reset_pending = true;\n",
         "        rp->reset_pending = !lc_votes(rp->lc.state);\n"),
    ],
    'd27-ctl-owned-by-service-user': [
        ('src/proxy/statusdev.c',
         "    ctl_attr.uid = 0;\n"
         "    ctl_attr.gid = 0;\n",
         "    /* DEFECT: the ctl file is left to the proxy's own user, which is the replicas' user too */\n"),
    ],
    'd28-ability-too-many': [
        ('src/common/privilege.c',
         "    { PROCMGR_AID_MAP_FIXED, \"map_fixed\", KEEP_SELF, KEEP_NO },\n",
         "    { PROCMGR_AID_MAP_FIXED, \"map_fixed\", KEEP_SELF, KEEP_NO },\n"
         "    { PROCMGR_AID_FORK, \"fork\", KEEP_SELF, KEEP_NO }, /* DEFECT: an ability the proxy does not need */\n"),
    ],
    'd29-root-group-kept': [
        ('src/common/privilege.c',
         "        if (setgroups(1, &gid) == -1) {\n",
         "        if (0 && setgroups(1, &gid) == -1) { /* DEFECT: root's other groups are kept */\n"),
    ],
    'd30-service-keeps-what-it-has': [
        ('demo/counter/counter_svc.c',
         "    if (tmr_service_not_root(\"counter_svc\") != 0) {\n",
         "    if (0 && tmr_service_not_root(\"counter_svc\") != 0) { /* DEFECT: the service gives nothing up */\n"),
    ],
    'd32-client-keeps-root': [
        ('demo/lander/lander_sim.c',
         "    if (tmr_client_not_root(\"lander_sim\") != 0) {\n",
         "    if (0 && tmr_client_not_root(\"lander_sim\") != 0) { /* DEFECT: the client stays what it was started as */\n"),
    ],
    'd33-policy-type-not-taken': [
        ('src/common/privilege.c',
         "    if (secpol_type_id() == 0 && role == TMR_ROLE_PROXY\n",
         "    if (0 && secpol_type_id() == 0 && role == TMR_ROLE_PROXY /* DEFECT: the proxy never takes the policy's type */\n"),
    ],
    'd34-policy-type-failure-not-fatal': [
        ('src/common/privilege.c',
         "            return errno != 0 ? errno : EPERM;\n",
         "            errno = 0; /* DEFECT: the proxy serves without the type */\n"),
    ],
    'd35-pump-goes-on-without-an-answer': [
        ('demo/pump/pump_sim.c',
         "        if (!answered) {\n            /* Any error from the dose service:",
         "        if (0 && !answered) { /* DEFECT: no alarm, the pump goes on */\n            /* Any error from the dose service:"),
    ],
    'd36-lander-takes-no-answer-for-an-answer': [
        ('demo/lander/lander_sim.c',
         "        throttle = client_throttle(&client, req.tick, answered, rep.throttle, req.alt_mm, req.vel_mmps);\n",
         "        throttle = client_throttle(&client, req.tick, 1 /* DEFECT: no fallback */, rep.throttle, req.alt_mm, req.vel_mmps);\n"),
    ],
    'd31-missing-ability-not-fatal': [
        ('src/proxy/statusdev.c',
         "        tmr_fatal(\"status device: resmgr_attach(%s): %s\", path, strerror(errno));\n"
         "    }\n"
         "    /*\n"
         "     * The operator's file",
         "        tmr_warn(\"status device: resmgr_attach(%s): %s\", path, strerror(errno)); /* DEFECT: the proxy goes on */\n"
         "        return;\n"
         "    }\n"
         "    /*\n"
         "     * The operator's file"),
    ],
    'd15-resync-never-verified': [
        (RESYNC,
         "        } else if (rc < 0 || (size_t)rc != rs.len\n"
         "                   || memcmp(rp->ctl_reply, g.replica[rs.donor[0]].ctl_reply, rs.len) != 0) {\n",
         "        } else if (rc >= 0 || (size_t)rc != rs.len\n"
         "                   || memcmp(rp->ctl_reply, g.replica[rs.donor[0]].ctl_reply, rs.len) != 0) {\n"),
    ],
    # D37 to D46: the take-over of tmr_proxy -k (PLAN.md 13.13; tests S30, S31, S32).
    'd37-takeover-digests-not-compared': [
        ('src/core/takeover.c',
         "            if (s[j].found && s[j].answered && s[j].digest == s[i].digest) {\n",
         "            if (s[j].found && s[j].answered) {\n"),
    ],
    'd38-takeover-survivors-stopped-early': [
        (KEEP,
         "        /* What an earlier take-over left unfinished goes before its place in the record is written over. */\n"
         "        stop_listed(false, true);\n",
         "        /* What an earlier take-over left unfinished goes before its place in the record is written over. */\n"
         "        stop_listed(true, true);\n"),
    ],
    'd39-takeover-committed-before-the-check': [
        (KEEP,
         "        k.rec.phase = TK_TAKEOVER;\n        k.rec.digest = k.digest;\n",
         "        k.rec.phase = TK_SERVING;\n        k.rec.digest = k.digest;\n"),
    ],
    'd40-latch-not-written': [
        (KEEP,
         "    snprintf(k.rec.reason, sizeof k.rec.reason, \"%s\", reason);\n    written();\n",
         "    snprintf(k.rec.reason, sizeof k.rec.reason, \"%s\", reason);\n    (void)pthread_mutex_unlock(&k.mtx);\n"),
    ],
    'd41-starts-not-counted': [
        (KEEP,
         "        (void)pthread_mutex_lock(&k.mtx);\n        k.rec.starts++;\n        written();\n",
         ""),
    ],
    'd42-window-stays-four': [
        ('src/proxy/voter.c',
         "        if (g.serving && g.undecided == 0 && (g.safe_stop || !resync_busy())\n"
         "            && (!keep_on() || g.safe_stop || voter_idle())) {\n",
         "        if (g.serving && g.undecided == 0 && (g.safe_stop || !resync_busy())) {\n"),
    ],
    'd43-lib-reader-may-set-state': [
        (LIBRARY,
         "(hdr.op == TMR_CTL_GET_STATE || hdr.op == TMR_CTL_DIGEST))) {\n",
         "(hdr.op == TMR_CTL_GET_STATE || hdr.op == TMR_CTL_DIGEST || hdr.op == TMR_CTL_SET_STATE))) {\n"),
    ],
    'd44-lib-anybody-may-read': [
        (LIBRARY,
         "    return keep && proxy_type != 0 && info.type_id == proxy_type ? FROM_READER : FROM_NOBODY;\n",
         "    return keep ? FROM_READER : FROM_NOBODY;\n"),
    ],
    'd45-record-open-to-the-service-user': [
        (KEEP,
         "    if (fstat(k.fd, &st) == -1 || !S_ISREG(st.st_mode) || st.st_uid != 0 || (st.st_mode & (S_IRWXG | S_IRWXO)) != 0) {\n",
         "    (void)fchmod(k.fd, 0666);\n"
         "    if (fstat(k.fd, &st) == -1 || !S_ISREG(st.st_mode) || st.st_uid != 0) {\n"),
    ],
    'd46-survivor-pid-not-compared': [
        (KEEP,
         "        if (got != coid || info.pid != l->who->pid) {\n",
         "        if (got != coid) {\n"),
    ],
    'd47-takeover-survivors-taken-to-agree': [
        ('src/core/takeover.c',
         "            if (s[j].found && s[j].answered && s[j].digest == s[i].digest) {\n",
         "            if (s[j].found && s[j].answered) { /* DEFECT: whoever answered is taken to agree with the first */\n"),
    ],
    # The review's addendum planted this as x33 and S33 accepted every SAFE_STOP it caused.
    'd48-two-survivors-never-enough': [
        (KEEP,
         "    mask = tk_vote(s, &digest);\n",
         "    mask = answered < 3u ? 0u : tk_vote(s, &digest); /* DEFECT: two survivors are never enough */\n"),
    ],
    # The two findings of the review's second addendum, as defects.
    'd49-answers-in-time-taken-out-as-late': [
        ('src/proxy/voter.c',
         "            if (at == 0 || at > rq->deadline_ns) {\n",
         "            if (at == 0 || at != 0) { /* DEFECT: an answer that is already here is left to its pulse */\n"),
    ],
    'd50-abandon-for-any-error': [
        (KEEP,
         "    if (!k.on || (err != ENXIO && err != ESRCH && err != EBADF)) {\n",
         "    if (!k.on) { /* DEFECT: whatever the error says */\n"),
    ],
    # The one finding of the review's third addendum, as a defect.
    'd51-entry-read-after-the-note': [
        ('src/proxy/worker.c',
         "                done = tmr_pack(rp->slot, gen, rq->seq);\n"
         "                (void)pthread_mutex_unlock(&rp->mtx);\n"
         "                test_hold(rp->slot, tmr_pack_seq(done));\n",
         "                (void)pthread_mutex_unlock(&rp->mtx);\n"
         "                test_hold(rp->slot, rq->seq);\n"
         "                done = tmr_pack(rp->slot, gen, rq->seq); /* DEFECT: the entry is read after the note */\n"),
    ],
    # Decision 55: the deadline change of 007a61a and d36225e is for a proxy with -k only.
    # Decision 59 (the audit's A3): service names of up to 96 characters.
    'd53-long-service-name-taken': [
        ('src/proxy/main.c',
         "    if (strlen(argv[optind]) > TMR_SERVICE_MAX) {\n",
         "    if (false) { /* DEFECT: any length is taken */\n"),
    ],
    'd54-replica-name-cut': [
        ('src/proxy/proxy.h',
         "#define TMR_NAME_MAX    (TMR_SERVICE_MAX + 16u)\n",
         "#define TMR_NAME_MAX    96 /* DEFECT: no room for the suffix of a long service name */\n"),
    ],
    'd52-deadline-change-without-k': [
        ('src/proxy/worker.c',
         "            if (keep_on()) { /* -k only (decision 55) */\n",
         "            if (true) { /* DEFECT: the note for every proxy */\n"),
        ('src/proxy/voter.c',
         "    if (keep_on() && slot >= 0 && slot < TMR_SLOTS) { /* -k only (decision 55) */\n",
         "    if (slot >= 0 && slot < TMR_SLOTS) { /* DEFECT: for every proxy */\n"),
        ('src/proxy/voter.c',
         "    if (keep_on()) {\n        take_answers_in_time(); /* -k only (decision 55) */\n",
         "    if (true) {\n        take_answers_in_time(); /* DEFECT: for every proxy */\n"),
        ('src/proxy/voter.c',
         "    if (keep_on()) {\n        memset(rq->done_ns, 0, sizeof rq->done_ns);",
         "    if (true) {\n        memset(rq->done_ns, 0, sizeof rq->done_ns);"),
    ],
    # ---- The independent review of the branch recover ----
    # r01 to r10 were planted by the reviewer, one at a time, on the spare VM. Each is named in MANIFEST with
    # the tests that should catch it; the report says which did.
    'r01-takeover-one-survivor-enough': [
        ('src/core/takeover.c',
         "        if ((mask & (mask - 1u)) != 0) { /* two bits or more */\n",
         "        if (mask != 0) { /* DEFECT: one survivor that answered is enough */\n"),
    ],
    'r02-install-not-read-back': [
        (KEEP,
         "            k.step[slot] = KS_VERIFY;\n            ctl_send(rp, TMR_CTL_GET_STATE, NULL, 0);\n            return true;\n",
         "            k.step[slot] = KS_DONE; /* DEFECT: promoted without reading the state back */\n"
         "            lifecycle_promote(slot);\n            return true;\n"),
    ],
    'r03-latch-cleared-at-start': [
        (KEEP,
         "    for (int i = 0; i < TMR_SLOTS; i++) {\n        bool owner = (k.rec.owners & (1u << i)) != 0;\n\n"
         "        list(i, k.rec.gen[i], (pid_t)k.rec.pid[i], k.rec.phase == TK_SERVING && owner);\n",
         "    if (k.rec.phase == TK_SAFE_STOP) {\n        k.rec.phase = TK_SERVING; /* DEFECT: a latched SAFE_STOP is cleared at the start */\n    }\n"
         "    for (int i = 0; i < TMR_SLOTS; i++) {\n        bool owner = (k.rec.owners & (1u << i)) != 0;\n\n"
         "        list(i, k.rec.gen[i], (pid_t)k.rec.pid[i], k.rec.phase == TK_SERVING && owner);\n"),
    ],
    'r04-intake-before-old-stopped': [
        (KEEP,
         "    bool            pending;  /* a take-over: the new replicas are given the state before the group serves */\n",
         "    bool            pending;  /* a take-over: the new replicas are given the state before the group serves */\n"
         "    bool            late_stop; /* DEFECT */\n"),
        (KEEP,
         "void keep_decided(void)\n{\n    if (!k.on) {\n        return;\n    }\n",
         "static void keep_gate_late(void);\n\nvoid keep_decided(void)\n{\n    if (!k.on) {\n        return;\n    }\n"
         "    if (k.late_stop) {\n        keep_gate_late();\n    }\n"),
        (KEEP,
         "    die_at(\"committed\");\n    stop_listed(true, true);\n",
         "    die_at(\"committed\");\n    k.pending = false;\n"
         "    k.late_stop = true; /* DEFECT: the name is attached and requests are taken while the old replicas run */\n"
         "}\n\nstatic void keep_gate_late(void)\n{\n    k.late_stop = false;\n    stop_listed(true, true);\n"),
    ],
    'r05-latch-after-refusal': [
        ('src/proxy/voter.c',
         "        keep_latch(\"no_majority\"); /* -k: in the record before the refusal */\n"
         "        keep_test_refusal();\n"
         "        (void)MsgError(rq->rcvid, EIO);\n",
         "        keep_test_refusal();\n"
         "        (void)MsgError(rq->rcvid, EIO);\n"
         "        keep_latch(\"no_majority\"); /* DEFECT: after the refusal */\n"),
    ],
    'r06-bytes-of-first-answer': [
        (KEEP,
         "        if (looks[i] != NULL && (mask & (1u << p->slot)) != 0) {\n",
         "        if (k.state == NULL && looks[i] != NULL && looks[i]->kind == NULL) {\n"
         "            k.state = looks[i]->state; /* DEFECT: the bytes of the first survivor that answered, agreeing or not */\n"
         "            k.len = (size_t)looks[i]->len;\n        }\n"
         "        if (looks[i] != NULL && (mask & (1u << p->slot)) != 0) {\n"),
    ],
    'r07-state-not-checked-against-digest': [
        (KEEP,
         "            } else if (len < 0 || (size_t)len > TMR_STATE_MAX || tmr_digest64(l->state, (size_t)len) != digest) {\n",
         "            } else if (len < 0 || (size_t)len > TMR_STATE_MAX) { /* DEFECT: the bytes are not checked against the digest */\n"),
    ],
    'r08-orderly-stop-ends-takeover': [
        (KEEP,
         "    if (k.rec.phase != TK_SERVING && k.rec.phase != TK_FORMING) {\n",
         "    if (k.rec.phase != TK_SERVING && k.rec.phase != TK_FORMING && k.rec.phase != TK_TAKEOVER) { /* DEFECT */\n"),
    ],
    'r09-unchecked-process-stopped': [
        (KEEP,
         "                     (int)p->pid, kind);\n            continue;\n        }\n",
         "                     (int)p->pid, kind); /* DEFECT: and it is stopped all the same */\n        }\n"),
    ],
    'r10-record-older-copy-wins': [
        ('src/core/record.c',
         "    if (va && (!vb || ra.seq >= rb.seq)) {\n",
         "    if (va && (!vb || ra.seq <= rb.seq)) { /* DEFECT: the older copy counts */\n"),
    ],
}


def main():
    for name, edits in DEFECTS.items():
        files = {}
        for path, old, new in edits:
            if path not in files:
                with open(os.path.join(ROOT, path)) as f:
                    files[path] = f.read()
            n = files[path].count(old)
            if n != 1:
                sys.exit(f"{name}: {path}: the text to change occurs {n} times, not once:\n{old}")
            files[path] = files[path].replace(old, new)
        patch = ''
        for path, text in files.items():
            with tempfile.NamedTemporaryFile('w', suffix='.c', delete=False) as tmp:
                tmp.write(text)
            r = subprocess.run(['diff', '-u', '--label', 'a/' + path, '--label', 'b/' + path,
                                os.path.join(ROOT, path), tmp.name], capture_output=True, text=True)
            os.remove(tmp.name)
            patch += r.stdout
        with open(os.path.join(HERE, name + '.patch'), 'w') as f:
            f.write(patch)
        changed = sum(1 for line in patch.splitlines()
                      if line.startswith(('+', '-')) and not line.startswith(('+++', '---')))
        print(f"{name}: {changed} changed lines")


if __name__ == '__main__':
    main()
