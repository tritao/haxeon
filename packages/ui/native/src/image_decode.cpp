#include "image_decode.h"

#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#if defined(__EMSCRIPTEN__)
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_ONLY_GIF
#if !defined(NKUI_EMBED_DEFAULT_FONT)
#define STBI_NO_STDIO
#endif
#endif
#include "stb_image.h"

#include <limits>
#include <memory>

namespace nkui {
namespace {

class StbImageDecoder final : public ImageDecoder {
  public:
    bool decode_file(const char *path, DecodedImage &out_image) const override {
        out_image = {};
#if defined(STBI_NO_STDIO)
        (void)path;
        return false;
#else
        if (!path || !*path)
            return false;

        int width = 0;
        int height = 0;
        int channels = 0;
        stbi_uc *decoded = stbi_load(path, &width, &height, &channels, 4);
        return take(decoded, width, height, out_image);
#endif
    }

    bool decode_memory(const uint8_t *data, size_t size, DecodedImage &out_image) const override {
        out_image = {};
        if (!data || !size || size > static_cast<size_t>(std::numeric_limits<int>::max()))
            return false;

        int width = 0;
        int height = 0;
        int channels = 0;
        stbi_uc *decoded = stbi_load_from_memory(data, static_cast<int>(size), &width, &height, &channels, 4);
        return take(decoded, width, height, out_image);
    }

    const char *name() const override { return "stb_image"; }

  private:
    // The decode must finish before its size is read, so callers decode into a local first.
    static bool take(stbi_uc *decoded, int width, int height, DecodedImage &out_image) {
        using StbPixels = std::unique_ptr<uint8_t, decltype(&stbi_image_free)>;
        StbPixels pixels(decoded, stbi_image_free);
        if (!pixels || width <= 0 || height <= 0)
            return false;

        const uint64_t byte_count = static_cast<uint64_t>(width) * height * 4u;
        if (byte_count > std::numeric_limits<uint32_t>::max())
            return false;

        out_image.width = static_cast<uint32_t>(width);
        out_image.height = static_cast<uint32_t>(height);
        out_image.rgba8.assign(pixels.get(), pixels.get() + static_cast<size_t>(byte_count));
        return true;
    }
};

} // namespace

const ImageDecoder &default_image_decoder() {
    static const StbImageDecoder decoder;
    return decoder;
}

} // namespace nkui
