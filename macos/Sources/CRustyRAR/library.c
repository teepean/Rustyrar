/* Nothing but a check, so that a missing engine does not end in a riddle from the linker. As the
   library is named here, the package is also linked again when cargo has rebuilt it. */
#if !__has_include(RUSTYRAR_LIBRARY)
#error "The RustyRAR engine is not built. Run: MACOSX_DEPLOYMENT_TARGET=13.0 cargo build --release -p rustyrar-ffi (or set RUSTYRAR_LIB_DIR to the folder of librustyrar_ffi.a)"
#endif
