/*
 * tmr_proxy event log. PLAN.md section 2.8.
 *
 * Every line goes to two places: stdout, where a person or a test script
 * reads it, and slog2, in the buffer set the proxy registers; read it with
 * slog2info:
 *
 *     slog2info -b tmr_proxy            everything
 *     slog2info -b tmr_proxy -e 1       fault events only
 *
 * The buffer set is named "tmr_proxy" and has one buffer, "events". Fault
 * events are written with severity WARNING and code TMR_LOG_FAULT; they
 * carry the sequence number, slot, generation and kind of the fault.
 * Everything else is INFO with code TMR_LOG_INFO.
 *
 * If the registration fails, the proxy says so once and carries on with
 * stdout alone.
 */
#include "proxy.h"

#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/slog2.h>

#define TMR_LOG_INFO  0u
#define TMR_LOG_FAULT 1u

#define LOG_PAGES 8 /* 4 KiB each */

static slog2_buffer_t events;
static bool           registered;

void log_init(void)
{
    slog2_buffer_set_config_t cfg;

    memset(&cfg, 0, sizeof cfg);
    cfg.buffer_set_name = "tmr_proxy";
    cfg.num_buffers = 1;
    cfg.verbosity_level = SLOG2_INFO;
    cfg.buffer_config[0].buffer_name = "events";
    cfg.buffer_config[0].num_pages = LOG_PAGES;
    if (slog2_register(&cfg, &events, 0) == -1) {
        (void)fputs("tmr_proxy: slog2_register failed; logging to stdout only\n", stdout);
        return;
    }
    registered = true;
}

static void emit(uint16_t code, uint8_t severity, const char *fmt, va_list ap)
{
    char line[1024]; /* the longest line is the statistics, with every counter the proxy has */
    static const char prefix[] = "tmr_proxy: ";
    size_t n = sizeof prefix - 1u;

    memcpy(line, prefix, n);
    (void)vsnprintf(line + n, sizeof line - n - 1u, fmt, ap);
    if (registered) {
        (void)slog2f(events, code, severity, "%s", line + n);
    }
    strcat(line, "\n");
    (void)fputs(line, stdout); /* one fputs() per line: our code never writes a line in parts */
}

void tmr_log(const char *fmt, ...)
{
    va_list ap;

    va_start(ap, fmt);
    emit(TMR_LOG_INFO, SLOG2_INFO, fmt, ap);
    va_end(ap);
}

void tmr_warn(const char *fmt, ...)
{
    va_list ap;

    va_start(ap, fmt);
    emit(TMR_LOG_FAULT, SLOG2_WARNING, fmt, ap);
    va_end(ap);
}

void tmr_fatal(const char *fmt, ...)
{
    char line[400];
    va_list ap;

    va_start(ap, fmt);
    (void)vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    tmr_warn("fatal: %s", line);
    keep_on_fatal(); /* -k: a proxy that ends like this while it serves leaves SAFE_STOP in its record */
    tmr_shutdown(1);
}
