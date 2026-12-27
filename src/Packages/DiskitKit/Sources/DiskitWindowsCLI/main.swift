import DiskitWindowsCommand
import WinSDK

@main
struct DiskitWindowsMain {
    static func main() async {
        let result = await WindowsScanCommand.execute(arguments: CommandLine.arguments)
        ExitProcess(UINT(bitPattern: WindowsScanCommand.deliver(result)))
    }
}
