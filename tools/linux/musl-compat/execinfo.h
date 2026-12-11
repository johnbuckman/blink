/* musl has no glibc backtraces. OpenCASCADE includes this only to print a stack trace
   on a crash; with these stubs it prints none. (tools/linux/build.sh occt) */
#ifndef BLINK_EXECINFO_H
#define BLINK_EXECINFO_H
#ifdef __cplusplus
extern "C" {
#endif
static inline int backtrace(void **buffer, int size) { (void)buffer; (void)size; return 0; }
static inline char **backtrace_symbols(void *const *buffer, int size) { (void)buffer; (void)size; return 0; }
static inline void backtrace_symbols_fd(void *const *buffer, int size, int fd) { (void)buffer; (void)size; (void)fd; }
#ifdef __cplusplus
}
#endif
#endif
