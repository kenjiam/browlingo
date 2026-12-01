#include <stdbool.h>
#include <stdint.h>

uint32_t BLCRC32(const void *bytes, uint32_t size);
bool BLInflate(const void *input, uint32_t inputSize, void *output, uint32_t outputSize);
