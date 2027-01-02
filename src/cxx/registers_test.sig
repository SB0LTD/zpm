//! @zpm/cxx: registers.sig, by the text that comes out.

const t = @import("run_test.sig");
const c17 = @import("c_test.sig").c17;

test "variables in registers of the whole file" {
    try t.writes(c17,
        \\register unsigned long current_stack_pointer asm("rsp");
        \\register char *frame __asm__("rbp");
        \\unsigned long here(void) { return current_stack_pointer; }
        \\int near(int x) { char c; return (unsigned long)&c - current_stack_pointer < 4096 && frame != 0; }
        \\void call(void) { asm volatile("call other" : "+r"(current_stack_pointer) :: "rax"); }
        \\void set(unsigned long x) { current_stack_pointer = x; }
        \\int main(void) { return 0; }
    , "");
    try t.refusedIn(c17, "register long r asm(\"rbx\"); int main(void) { return r != 0; }", "values are there too");
    try t.refusedIn(c17, "register long r asm(\"rsp\"); int main(void) { return &r != 0; }", "no address");
    try t.refusedIn(c17, "register double r asm(\"rsp\"); int main(void) { return 0; }", "only an integer");
    try t.refusedIn(c17, "register long r asm(\"rsp\") = 1; int main(void) { return 0; }", "no value");
}

test "naked functions" {
    try t.writes(c17,
        \\struct s { long a, b; };
        \\__attribute__((naked)) long second(struct s *p) { asm("movq %c0(%%rdi), %%rax\n\tret" :: "i"(__builtin_offsetof(struct s, b)) : "rax"); }
        \\int main(void) { return 0; }
    , "second:\n\tmovq 8(%rdi), %rax\n\tret\n");
    try t.writes(c17,
        \\__attribute__((__naked__, noinline)) static void f(void) { __asm__ volatile("ret"); }
        \\int main(void) { f(); return 0; }
    , "f:\n\tret\n");
}
