/// Mobile re-export of the shared [ainet_core] fragmentation engine.
///
/// Slicing (PacketFragmenter), bounded reassembly (PacketReassembler,
/// FragmentAssemblySession) and the stream framer (NetworkFramer) now live
/// in package:ainet_core/protocol.dart.
library;

export 'package:ainet_core/protocol.dart'
    show
        FragmentAssemblySession,
        NetworkFramer,
        PacketFragmenter,
        PacketReassembler,
        kDefaultMaxChunkSize,
        kFlagCompressed,
        kFlagEncrypted,
        kFlagIsFragmented,
        kFlagIsLastFragment,
        kFragmentHeaderSize,
        kFragmentSessionTtl;
