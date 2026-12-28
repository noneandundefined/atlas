#include <stdio.h>

// A pre-main TSan address-space collision is distinguishable from a crash
// in the tested program. Linked only into the isolated release checks.
#ifdef ATLAS_SERVER_TSAN
extern int __real_main(int argc, char** argv);

int __wrap_main(int argc, char** argv)
#else
extern int __real_main(void);

int __wrap_main(void)
#endif
{
    if (puts("atlas-main") == EOF || fflush(stdout))
    {
        return 1;
    }

#ifdef ATLAS_SERVER_TSAN
    return __real_main(argc, argv);
#else
    return __real_main();
#endif
}
