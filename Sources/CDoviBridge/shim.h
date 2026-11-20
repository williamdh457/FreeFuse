#include <stdint.h>
#include <stddef.h>
typedef struct Context FF_DoviContext;
FF_DoviContext *ff_dovi_create(void);
void ff_dovi_destroy(FF_DoviContext *ctx);
char *ff_dovi_parse(FF_DoviContext *ctx, const uint8_t *data, size_t count);
void ff_dovi_free(char *text);
