#include "ArchiveSupport.h"
#include <zlib.h>

uint32_t BLCRC32(const void *bytes, uint32_t size) {
    return (uint32_t)crc32(0, bytes, size);
}

bool BLInflate(const void *input, uint32_t inputSize, void *output, uint32_t outputSize) {
    unsigned char emptyOutput;
    z_stream stream = {0};
    stream.next_in = (Bytef *)input;
    stream.avail_in = inputSize;
    stream.next_out = outputSize ? output : &emptyOutput;
    stream.avail_out = outputSize ? outputSize : 1;
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) {
        return false;
    }
    int result = inflate(&stream, Z_FINISH);
    bool valid = result == Z_STREAM_END && stream.total_in == inputSize && stream.total_out == outputSize;
    inflateEnd(&stream);
    return valid;
}
