/*
 * A 64-bit digest of a block of bytes: FNV-1a. Used to compare the states of
 * replicas without moving them (PLAN.md 3.5). It guards against accidents,
 * not against an adversary. Pure C11, tested on the host.
 */
#ifndef TMR_DIGEST_H
#define TMR_DIGEST_H

#include <stddef.h>
#include <stdint.h>

uint64_t tmr_digest64(const void *data, size_t len);

#endif
