package haxeon.image;

import nativekit.ffi.NativeKitImageTypes;

/** Encoded raster container format recognized by `Images.probeBytes` and `Images.decodeBytes`. */
typedef ImageFormat = NativeKitImageTypes.ImageFormat;

/** Tightly packed CPU pixel layout accepted by decode, resize, and encode operations. */
typedef PixelFormat = NativeKitImageTypes.PixelFormat;

/** Resampling kernel used by `Images.resize` and `Images.thumbnailBytes`. */
typedef ResizeFilter = NativeKitImageTypes.ResizeFilter;
