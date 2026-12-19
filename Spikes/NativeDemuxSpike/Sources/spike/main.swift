import Foundation

let args = Array(CommandLine.arguments.dropFirst())
guard let mode = args.first, args.count >= 2 else {
    print("usage: spike info <file> [seekSec...] | spike play <file> [options]"); exit(2)
}
do {
    switch mode {
    case "info": try runInfo(args[1], seeks: args.dropFirst(2).compactMap(Double.init))
    case "play": try runPlay(args[1], Array(args.dropFirst(2)))
    default: print("unknown mode \(mode)"); exit(2)
    }
} catch { log("error: \(error)"); exit(1) }
