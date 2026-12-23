import AppifierRuntime

@main
enum Main {
    static func main() {
        AppifierApp.run(
            AppConfiguration(
                frontend: .init(service: "{{.Frontend.Service}}", port: {{.Frontend.Port}}, host: "{{.Host}}"),
                encryption: .{{.LibraryFile.Encrypted}},
                virtualMachine: .init(cpus: {{.CPUs}}, memoryMiB: {{.MemoryMiB}}, diskSync: .{{.DiskSync}}),
                services: "services.json"{{if .Automation}},
                automation: true{{end}}
            ))
    }
}
