#include <stdio.h>

// A pre-main TSan address-space collision is distinguishable from a crash
// in the tested program. Linked only into the isolated release checks.
extern int __real_main(void);

int __wrap_main(void)
{
    if (puts("atlas-main") == EOF || fflush(stdout))
    {
        return 1;
    }

    return __real_main();
}
