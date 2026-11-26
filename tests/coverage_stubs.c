// Linked into coverage builds (zig build -Dcoverage) only. The `fuzz` flag that
// zig-cov relies on also links Zig's libfuzzer, which expects these symbols
// from Zig's own test runner. rtz and test_runner.zig never start the fuzzer,
// so they are never called. They are left uninstrumented: Zig emits counters
// for C code but no PC-table entries, and zig-cov rejects a mismatched table.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#define STUB __attribute__((no_sanitize("coverage"))) _Noreturn

struct slice {
    const uint8_t *ptr;
    size_t len;
};

STUB struct slice runner_test_name(uint32_t i) { (void)i; abort(); }
STUB void runner_test_run(uint32_t i) { (void)i; abort(); }
STUB void runner_broadcast_input(uint32_t i, struct slice s) { (void)i; (void)s; abort(); }
STUB void runner_start_input_poller(void) { abort(); }
STUB void runner_stop_input_poller(void) { abort(); }
STUB bool runner_futex_wait(const uint32_t *p, uint32_t v) { (void)p; (void)v; abort(); }
STUB void runner_futex_wake(const uint32_t *p, uint32_t n) { (void)p; (void)n; abort(); }
