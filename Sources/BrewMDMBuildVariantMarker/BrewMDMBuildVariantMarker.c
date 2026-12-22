#include "BrewMDMBuildVariantMarker.h"

// Every shipped product links this target, so packaging can refuse a product
// built for the other variant. Nothing reads the marker at run time: `used`
// keeps it through the compiler and the linker's dead stripping. It is C because
// a Swift constant that no code reads may be dropped from the binary.
#if defined(BREWMDM_BUILD_VARIANT_TEST)
__attribute__((used)) const char brewmdm_build_variant_marker[] =
    "brewmdm-build-variant:test";
#elif defined(BREWMDM_BUILD_VARIANT_PRODUCTION)
__attribute__((used)) const char brewmdm_build_variant_marker[] =
    "brewmdm-build-variant:production";
#else
#error "A BrewMDM build variant must be selected by Package.swift"
#endif
