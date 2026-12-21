import Foundation

@main struct Render {
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let options = Set(args.dropFirst(4))
        guard args.count >= 4, options.isSubset(of: ["--literal", "--heic", "--proraw"]),
              args[1] != "--chart" || !(options.contains("--heic") || options.contains("--proraw")),
              !(options.contains("--heic") && options.contains("--proraw")) else {
            throw FilmError.message("Usage: render RESOURCES SOURCE|--chart NEW_OUTPUT_DIR STOCK [--literal] [--heic|--proraw]")
        }
        let resources = URL(fileURLWithPath: args[0])
        let source = URL(fileURLWithPath: args[1])
        let output = URL(fileURLWithPath: args[2], isDirectory: true)
        let isChart = args[1] == "--chart"
        guard !FileManager.default.fileExists(atPath: output.path) else {
            throw FilmError.message("Choose a new output directory.")
        }
        guard let stock = try Stock.load(resources: resources).first(where: { $0.id == args[3] }) else {
            throw FilmError.message("Unknown stock ID. Check Resources/Stocks.json for available stocks.")
        }
        let input: Input = isChart ? .chart : options.contains("--heic") ? .heic : options.contains("--proraw") ? .proRAW : .imported
        let info = (input == .imported || input == .proRAW) ? try SceneDecoder.importInfo(url: source, requireDNG: false)
            : CaptureInfo(iso: Double(stock.iso))
        var settings = Settings()
        settings.quality = options.contains("--literal") ? .literal : .equivalent
        let frame = Frame(id: UUID(), date: Date(), stock: stock, seed: 0x817ca21b, input: input, capture: info)
        let runID = UUID()
        let run = frame.run(runID, in: output)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let original = frame.original(in: output)
        if isChart { try Data("{}".utf8).write(to: original, options: .atomic) }
        else { try FileManager.default.copyItem(at: source, to: original) }

        let report = Report(id: runID, frame: frame.id, stock: stock, seed: frame.seed, input: input,
                            capture: info, settings: settings, engine: Developer.revision, appVersion: "0.2.4",
                            os: ProcessInfo.processInfo.operatingSystemVersionString)
        _ = try await Developer(resources: resources).render(frame: frame, directory: output, run: run,
                                                              settings: settings, report: report, sourceOverride: isChart ? nil : source) { _ in }
        print(run.path)
    }
}
