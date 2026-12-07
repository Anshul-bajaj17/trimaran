# Trimaran: cross-build for QNX 8.0 x86_64, and host-side unit tests.
# The design is in DESIGN.md.
#
#   make              cross-build every target program into build/x86_64/
#   make host-test    build and run the host unit tests (needs only gcc)
#   make deploy       copy the target programs to the running VM
#   make m1           run the M1 acceptance test on the VM
#   make soak         the fault-free soak on the VM: 100,000 requests and more, no replica taken for faulty
#   make image        build the VM's image with the programs in it and a check at every boot (VM stopped)
#   make evidence     one transcript: the build, the target, a group seen with the QNX tools, the whole suite
#   make target-test  run the scenario tests (S1, S2, ...) on the VM
#   make demo         the five scenes of the lander demo on the VM, in this terminal (100x34 or larger)
#   make demo-pump    the five scenes of the infusion pump simulation on the VM, in this terminal (100x34 or larger)
#   make sweep-pump   the pump's scenes 2 to 5 for seeds 1 to 20 in all three configurations
#   make sweep        scenes 2 to 4 for seeds 1 to 20 in all three configurations, with a table of counts
#   make campaign     the seeded fault campaign, seeds 1 to 200 in all three configurations; writes its report
#   make mutation-test  plant each defect of tests/mutations/ in turn and require the test aimed at it to fail
#   make timing       time the project's own software on the VM: the time the proxy adds to a request, fault to
#                     rejoin, and how long clients are held meanwhile (TIMING.md); writes reports/timing-<date>.txt
#   make clean
#
# The VM must be running for deploy, m1, soak, evidence, target-test, demo, demo-pump, sweep, sweep-pump, campaign,
# mutation-test and timing
# (scripts/vm-run.sh).

QNX_SDP_DIR ?= $(HOME)/qnx800
export QNX_HOST   ?= $(QNX_SDP_DIR)/host/linux/x86_64
export QNX_TARGET ?= $(QNX_SDP_DIR)/target/qnx

QCC        := $(QNX_HOST)/usr/bin/qcc
QAR        := $(QNX_HOST)/usr/bin/ntox86_64-ar
QCFLAGS    := -Vgcc_ntox86_64 -std=c11 -D_QNX_SOURCE -Wall -Wextra -Werror -Wconversion -g
HOSTCC     ?= gcc
HOSTCFLAGS := -std=c11 -Wall -Wextra -Werror -Wconversion -g -fsanitize=address,undefined \
              -fno-omit-frame-pointer

T := build/x86_64
H := build/host

PROXY_SRC  := src/proxy/main.c src/proxy/voter.c src/proxy/worker.c src/proxy/deadline.c \
              src/proxy/lifecycle.c src/proxy/resync.c src/proxy/statusdev.c src/proxy/log.c \
              src/proxy/keep.c src/core/record.c src/core/takeover.c \
              src/core/vote.c src/core/fsm.c src/core/digest.c src/common/privilege.c
PROXY_HDR  := src/proxy/proxy.h src/core/vote.h src/core/fsm.h src/core/digest.h src/core/record.h src/core/takeover.h \
              include/tmr/protocol.h include/tmr/privilege.h
LIB        := $(T)/libtmr_replica.a
LIB_HDR    := include/tmr/replica.h include/tmr/protocol.h include/tmr/privilege.h
BINS       := $(T)/tmr_proxy $(T)/counter_svc $(T)/counter_svc_v_answer $(T)/counter_svc_v_state $(T)/counter_client $(T)/prio_check $(T)/edge_client \
              $(T)/ctl_client $(T)/policy_probe $(T)/guidance_svc $(T)/lander_sim $(T)/faultctl $(T)/dash \
              $(T)/dose_svc $(T)/pump_sim $(T)/pumpctl $(T)/pump_dash $(T)/restarter
LANDER_DEP := demo/lander/lander.h demo/lander/lander_model.c
PUMP_DEP   := demo/pump/pump.h demo/pump/pump_model.c
FEED_DEP   := demo/viewer_feed.h demo/viewer_feed.c

.PHONY: all host-test deploy m1 soak image evidence target-test mutation-test demo demo-pump sweep sweep-pump campaign lock-test \
	timing view view-pump view-replay viewer-test clean
all: $(BINS) $(LIB) build/secpol.bin

$(T) $(T)/obj $(H):
	mkdir -p $@

$(T)/tmr_proxy: $(PROXY_SRC) $(PROXY_HDR) | $(T)
	$(QCC) $(QCFLAGS) -Isrc/core -Iinclude -o $@ $(PROXY_SRC) -lslog2 -lsecpol

# libtmr_replica: what a service that keeps state links, so that a restarted replica can be given the state
# (include/tmr/replica.h). The archive is all a service needs besides the two headers in include/tmr.
$(T)/obj/tmr_replica.o: src/libreplica/tmr_replica.c $(LIB_HDR) src/core/digest.h | $(T)/obj
	$(QCC) $(QCFLAGS) -Iinclude -Isrc/core -c -o $@ $<

$(T)/obj/digest.o: src/core/digest.c src/core/digest.h | $(T)/obj
	$(QCC) $(QCFLAGS) -c -o $@ $<

# What gives up root and keeps the abilities of the role (include/tmr/privilege.h): in the library for the
# services, and compiled into the proxy.
$(T)/obj/privilege.o: src/common/privilege.c include/tmr/privilege.h | $(T)/obj
	$(QCC) $(QCFLAGS) -Iinclude -c -o $@ $<

$(LIB): $(T)/obj/tmr_replica.o $(T)/obj/digest.o $(T)/obj/privilege.o
	rm -f $@
	$(QAR) rcs $@ $^

$(T)/counter_svc: demo/counter/counter_svc.c demo/counter/counter.h $(LIB_HDR) $(LIB) | $(T)
	$(QCC) $(QCFLAGS) -Iinclude -o $@ $< $(LIB) -lsecpol

# Two other builds of the counter service, for the test of an update of one replica at a time (S24 part 7):
# one that answers ADD differently and one whose state has another size.
$(T)/counter_svc_v_answer: demo/counter/counter_svc.c demo/counter/counter.h $(LIB_HDR) $(LIB) | $(T)
	$(QCC) $(QCFLAGS) -DCOUNTER_VARIANT=1 -Iinclude -o $@ $< $(LIB) -lsecpol

$(T)/counter_svc_v_state: demo/counter/counter_svc.c demo/counter/counter.h $(LIB_HDR) $(LIB) | $(T)
	$(QCC) $(QCFLAGS) -DCOUNTER_VARIANT=2 -Iinclude -o $@ $< $(LIB) -lsecpol

$(T)/counter_%: demo/counter/counter_%.c demo/counter/counter.h | $(T)
	$(QCC) $(QCFLAGS) -o $@ $<

# The lander demo (PLAN.md 2.10). The models are pure C11 and shared with the host tests.
$(T)/guidance_svc: demo/lander/guidance_svc.c $(LANDER_DEP) $(LIB_HDR) $(LIB) | $(T)
	$(QCC) $(QCFLAGS) -Iinclude -Isrc/core -Idemo/lander -o $@ $< demo/lander/lander_model.c $(LIB) -lsecpol

$(T)/lander_sim: demo/lander/lander_sim.c $(LANDER_DEP) src/common/privilege.c include/tmr/privilege.h | $(T)
	$(QCC) $(QCFLAGS) -Iinclude -Idemo/lander -o $@ $< demo/lander/lander_model.c src/common/privilege.c -lsecpol

# The restart-only side of both demos: one service, restarted if it dies.
$(T)/restarter: demo/restarter.c | $(T)
	$(QCC) $(QCFLAGS) -o $@ $<

$(T)/faultctl: demo/lander/faultctl.c $(LANDER_DEP) | $(T)
	$(QCC) $(QCFLAGS) -Idemo/lander -o $@ $< demo/lander/lander_model.c

$(T)/dash: demo/lander/dash.c $(LANDER_DEP) $(FEED_DEP) | $(T)
	$(QCC) $(QCFLAGS) -Idemo/lander -Idemo -o $@ $< demo/lander/lander_model.c demo/viewer_feed.c

# The infusion pump simulation (PLAN.md 6.8), a second service behind the same proxy and library.
$(T)/dose_svc: demo/pump/dose_svc.c $(PUMP_DEP) $(LIB_HDR) $(LIB) | $(T)
	$(QCC) $(QCFLAGS) -Iinclude -Isrc/core -Idemo/pump -o $@ $< demo/pump/pump_model.c $(LIB) -lsecpol

$(T)/pump_sim: demo/pump/pump_sim.c $(PUMP_DEP) src/common/privilege.c include/tmr/privilege.h | $(T)
	$(QCC) $(QCFLAGS) -Iinclude -Idemo/pump -o $@ $< demo/pump/pump_model.c src/common/privilege.c -lsecpol

$(T)/pumpctl: demo/pump/pumpctl.c $(PUMP_DEP) | $(T)
	$(QCC) $(QCFLAGS) -Idemo/pump -o $@ $< demo/pump/pump_model.c

$(T)/pump_dash: demo/pump/pump_dash.c $(PUMP_DEP) $(FEED_DEP) | $(T)
	$(QCC) $(QCFLAGS) -Idemo/pump -Idemo -o $@ $< demo/pump/pump_model.c demo/viewer_feed.c

# Speaks the proxy's control protocol directly, to test the library without a proxy.
# What S28 uses to look at a security policy from the inside, and a service without the library.
$(T)/policy_probe: tests/clients/policy_probe.c | $(T)
	$(QCC) $(QCFLAGS) -o $@ $< -lsecpol

# The QNX security policy of the image (image/tmr.secpol; PLAN.md 6.14), compiled for scripts/image.sh.
build/secpol.bin: image/tmr.secpol
	@mkdir -p build
	$(dir $(QCC))secpolcompile -o $@ $<

$(T)/ctl_client: tests/clients/ctl_client.c include/tmr/protocol.h src/core/digest.c src/core/digest.h | $(T)
	$(QCC) $(QCFLAGS) -Iinclude -Isrc/core -o $@ tests/clients/ctl_client.c src/core/digest.c

# Clients used only by the on-target tests. They speak the counter protocol.
$(T)/%: tests/clients/%.c demo/counter/counter.h | $(T)
	$(QCC) $(QCFLAGS) -Idemo/counter -o $@ $<

# The program that times the project's own software from outside (TIMING.md). It is not part of "all", so a
# plain build, and the image and evidence made from it, are as they were. "make timing" builds it; once built
# it is in build/x86_64/ like the others and deploy.sh copies it.
$(T)/tmr_timing: tests/timing/tmr_timing.c demo/counter/counter.h | $(T)
	$(QCC) $(QCFLAGS) -Idemo/counter -o $@ $<

# Host unit tests: pure C11 sources only, built with the sanitizers on.
$(H)/test_vote: tests/host/test_vote.c tests/host/test.h src/core/vote.c src/core/vote.h | $(H)
	$(HOSTCC) $(HOSTCFLAGS) -Isrc/core -o $@ tests/host/test_vote.c src/core/vote.c

$(H)/test_fsm: tests/host/test_fsm.c tests/host/test.h src/core/fsm.c src/core/fsm.h | $(H)
	$(HOSTCC) $(HOSTCFLAGS) -Isrc/core -o $@ tests/host/test_fsm.c src/core/fsm.c

$(H)/test_digest: tests/host/test_digest.c tests/host/test.h src/core/digest.c src/core/digest.h | $(H)
	$(HOSTCC) $(HOSTCFLAGS) -Isrc/core -o $@ tests/host/test_digest.c src/core/digest.c

$(H)/test_models: tests/host/test_models.c tests/host/test.h demo/lander/lander_model.c demo/lander/lander.h | $(H)
	$(HOSTCC) $(HOSTCFLAGS) -Idemo/lander -o $@ tests/host/test_models.c demo/lander/lander_model.c

$(H)/test_pump: tests/host/test_pump.c tests/host/test.h $(PUMP_DEP) | $(H)
	$(HOSTCC) $(HOSTCFLAGS) -Idemo/pump -o $@ tests/host/test_pump.c demo/pump/pump_model.c

# The record and the start decision of a proxy that runs with -k (PLAN.md 13.13).
$(H)/test_record: tests/host/test_record.c tests/host/test.h src/core/record.c src/core/record.h src/core/digest.c | $(H)
	$(HOSTCC) $(HOSTCFLAGS) -Isrc/core -o $@ tests/host/test_record.c src/core/record.c src/core/digest.c

$(H)/test_takeover: tests/host/test_takeover.c tests/host/test.h src/core/takeover.c src/core/takeover.h src/core/record.h | $(H)
	$(HOSTCC) $(HOSTCFLAGS) -Isrc/core -o $@ tests/host/test_takeover.c src/core/takeover.c

# The viewer's stream (PLAN.md 6.11).
$(H)/test_feed: tests/host/test_feed.c tests/host/test.h demo/viewer_feed.c demo/viewer_feed.h | $(H)
	$(HOSTCC) $(HOSTCFLAGS) -Idemo -o $@ tests/host/test_feed.c demo/viewer_feed.c

host-test: $(H)/test_vote $(H)/test_fsm $(H)/test_digest $(H)/test_models $(H)/test_pump $(H)/test_feed $(H)/test_record $(H)/test_takeover
	$(H)/test_record
	$(H)/test_takeover
	$(H)/test_vote
	$(H)/test_fsm
	$(H)/test_digest
	$(H)/test_models
	$(H)/test_pump
	$(H)/test_feed
	python3 tests/host/test_newest.py

deploy: all
	scripts/deploy.sh

m1: all
	scripts/run_m1.sh

soak: all
	./scripts/run_soak.sh

# The image with the programs in it and a boot check (PLAN.md section 8); the VM must be stopped.
image: all
	./scripts/image.sh

# One transcript that shows the project built for and running on QNX 8.0 (PLAN.md 12.1).
evidence: all
	./scripts/evidence.sh

target-test: all
	scripts/run_target_tests.sh

demo: all
	scripts/demo.sh

sweep: all
	scripts/run_sweep.sh

demo-pump: all
	scripts/demo_pump.sh

sweep-pump: all
	scripts/run_pump_sweep.sh

campaign: all
	scripts/run_campaign.sh

timing: all $(T)/tmr_timing
	scripts/run_timing.sh

# Each patch is applied to a copy of the tree, never to the tree itself.
mutation-test: all
	scripts/run_mutation_tests.sh

clean:
	rm -rf build

# One run at a time on the VM: a second demo, test or deploy started beside a run must refuse (PLAN.md 6.10.2).
lock-test: all
	./scripts/lock_test.sh

# The graphical viewer (PLAN.md 6.11, and the viewer's briefs), in a browser at http://127.0.0.1:8642/.
# view and view-pump run the demo on the VM and show it live; its stream is kept beside its record.
# view-replay shows a saved stream: STREAM=<file>; by default the newest in reports/ by the time of
# its run (viewer/newest.py), of either demo, or with DEMO=lander or DEMO=pump the newest of that one.
# viewer-test checks the viewer against records: RECORDS="<record.txt> ...", by default the newest
# lander and pump records with a stream beside them; each as a replay and live, with the page opened
# before the stream's first line.
VIEW_PORT ?= 8642
STREAM ?=
DEMO ?=

view: all
	python3 viewer/serve.py live lander --port $(VIEW_PORT)

view-pump: all
	python3 viewer/serve.py live pump --port $(VIEW_PORT)

view-replay:
	python3 viewer/serve.py replay $(STREAM) $(if $(DEMO),--demo $(DEMO)) --port $(VIEW_PORT)

viewer-test:
	./scripts/viewer_test.sh $(RECORDS)
