#include <errno.h>
#include <stdio.h>

static int force_link_fallback(int from_fd, const char *from_name,
                               int to_fd, const char *to_name, unsigned int flags) {
    errno = ENOTSUP;
    return -1;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct {
    const void *replacement;
    const void *original;
} exclusive_rename = {
    (const void *)force_link_fallback,
    (const void *)renameatx_np
};
