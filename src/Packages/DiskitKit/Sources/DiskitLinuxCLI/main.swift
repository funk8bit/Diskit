import DiskitLinuxCommand
import Glibc

@main
struct DiskitLinuxMain {
    static func main() async {
        let result = await LinuxScanCommand.execute(arguments: CommandLine.arguments)
        exit(LinuxScanCommand.deliver(result))
    }
}
