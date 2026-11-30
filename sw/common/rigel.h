/* Rigel-1 bare-metal runtime API. */
#ifndef RIGEL_H
#define RIGEL_H

#include <stdint.h>
#include <stddef.h>
#include <stdarg.h>

#define RG_SYS_BASE     0x10000000UL
#define RG_SYS_EXIT     (RG_SYS_BASE + 0x00)
#define RG_SYS_CONSOLE  (RG_SYS_BASE + 0x08)
#define RG_SYS_NHARTS   (RG_SYS_BASE + 0x10)
#define RG_SYS_NCORES   (RG_SYS_BASE + 0x18)
#define RG_SYS_SIG      (RG_SYS_BASE + 0x20)
#define RG_SYS_L1I      (RG_SYS_BASE + 0x28)
#define RG_SYS_L1D      (RG_SYS_BASE + 0x30)
#define RG_SYS_L2       (RG_SYS_BASE + 0x38)
#define RG_SYS_L3       (RG_SYS_BASE + 0x40)
#define RG_SYS_SLICES   (RG_SYS_BASE + 0x48)
#define RG_SYS_MHZ      (RG_SYS_BASE + 0x50)

#define RG_CLINT_BASE     0x02000000UL
#define RG_CLINT_MSIP(h)  (RG_CLINT_BASE + 4UL * (h))
#define RG_CLINT_MTCMP(h) (RG_CLINT_BASE + 0x4000UL + 8UL * (h))
#define RG_CLINT_MTIME    (RG_CLINT_BASE + 0xBFF8UL)

#define RG_REG64(a) (*(volatile uint64_t *)(uintptr_t)(a))
#define RG_REG32(a) (*(volatile uint32_t *)(uintptr_t)(a))

#define rg_csr_read(csr) ({ uint64_t __v; __asm__ volatile ("csrr %0, " #csr : "=r"(__v)); __v; })
#define rg_csr_write(csr, val) __asm__ volatile ("csrw " #csr ", %0" :: "r"((uint64_t)(val)))
#define rg_csr_set(csr, val) __asm__ volatile ("csrs " #csr ", %0" :: "r"((uint64_t)(val)))
#define rg_csr_clear(csr, val) __asm__ volatile ("csrc " #csr ", %0" :: "r"((uint64_t)(val)))

static inline unsigned rg_hartid(void) { return (unsigned)rg_csr_read(mhartid); }
static inline unsigned rg_nharts(void) { return (unsigned)RG_REG64(RG_SYS_NHARTS); }
static inline unsigned rg_ncores(void) { return (unsigned)RG_REG64(RG_SYS_NCORES); }
static inline uint64_t rg_cycles(void) { return rg_csr_read(mcycle); }
static inline uint64_t rg_instret(void) { return rg_csr_read(minstret); }
static inline uint64_t rg_time(void) { return RG_REG64(RG_CLINT_MTIME); }
static inline void rg_fence(void) { __asm__ volatile ("fence rw, rw" ::: "memory"); }
static inline void rg_wfi(void) { __asm__ volatile ("wfi"); }
static inline void rg_signature(uint64_t v) { RG_REG64(RG_SYS_SIG) = v; }

/* console output: whole lines from different harts never interleave */
void rg_putc(char c);
void rg_puts(const char *s);
int  rg_printf(const char *fmt, ...);
int  rg_vsnprintf(char *buf, size_t n, const char *fmt, va_list ap);
int  rg_snprintf(char *buf, size_t n, const char *fmt, ...);

/* end the simulation (only needed from harts other than 0, or early) */
void rg_exit(uint64_t code) __attribute__((noreturn));

/* synchronisation */
typedef struct { volatile uint32_t v; } rg_lock_t;
void rg_lock(rg_lock_t *l);
void rg_unlock(rg_lock_t *l);
void rg_barrier(void);                    /* all harts */

/* trap handler hook: return the PC to resume at */
uint64_t rg_trap_handler(uint64_t cause, uint64_t epc, uint64_t tval, uint64_t *frame);

#endif
