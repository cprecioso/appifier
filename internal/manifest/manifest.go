// Package manifest defines services.json, the file with everything the runtime has
// to know about the services of an app.
//
// All that a compose file or an image says has been resolved by the time it gets
// here, so the runtime needs no knowledge of either. The Swift side is
// Manifest.Composition in runtime/Sources/AppifierCore/Manifest.swift;
// testdata/services.golden.json is checked by the tests of both.
package manifest

type Manifest struct {
	// Frontend is the service with the web page. The project of the app says it.
	Frontend Frontend `json:"-"`
	// InitImage is the framework's guest system, pinned by digest.
	InitImage string `json:"initImage"`
	// Secrets are generated once per document. Their values replace
	// SecretPlaceholder(name) wherever it appears in a service.
	Secrets []string `json:"secrets"`
	// Services are in start order.
	Services []Service `json:"services"`
}

type Frontend struct {
	Service string
	Port    int
}

type Service struct {
	Name  string `json:"name"`
	Image Image  `json:"image"`
	// Hostname is what the service sees as its own name.
	Hostname string `json:"hostname"`
	// Hostnames all resolve to the service from every other service.
	Hostnames        []string          `json:"hostnames"`
	Arguments        []string          `json:"arguments"`
	Environment      map[string]string `json:"environment"`
	User             string            `json:"user"`
	WorkingDirectory string            `json:"workingDirectory"`
	NoNewPrivileges  bool              `json:"noNewPrivileges"`
	// UseInit runs a small init as PID 1 in front of the service.
	UseInit          bool         `json:"useInit"`
	SharedMemoryMiB  int          `json:"sharedMemoryMiB"`
	StopSignal       string       `json:"stopSignal"`
	StopGraceSeconds float64      `json:"stopGraceSeconds"`
	Restart          Restart      `json:"restart"`
	Healthcheck      *Healthcheck `json:"healthcheck,omitempty"`
	DependsOn        []Dependency `json:"dependsOn"`
	Volumes          []Volume     `json:"volumes"`
	Tmpfs            []Tmpfs      `json:"tmpfs"`
	HostFiles        []HostFile   `json:"hostFiles"`
}

type Image struct {
	// Reference is pinned by digest and is what gets pulled.
	Reference string `json:"reference"`
	// Source is what the compose file asked for. Shown to people only.
	Source string `json:"source"`
}

type RestartPolicy string

const (
	RestartNo        RestartPolicy = "no"
	RestartAlways    RestartPolicy = "always"
	RestartOnFailure RestartPolicy = "on-failure"
)

type Restart struct {
	Policy RestartPolicy `json:"policy"`
	// MaxRetries only applies to on-failure. Zero means no limit.
	MaxRetries int `json:"maxRetries"`
}

type Healthcheck struct {
	Command            []string `json:"command"`
	IntervalSeconds    float64  `json:"intervalSeconds"`
	TimeoutSeconds     float64  `json:"timeoutSeconds"`
	StartPeriodSeconds float64  `json:"startPeriodSeconds"`
	Retries            int      `json:"retries"`
}

type DependencyCondition string

const (
	DependencyStarted   DependencyCondition = "started"
	DependencyHealthy   DependencyCondition = "healthy"
	DependencyCompleted DependencyCondition = "completed"
)

type Dependency struct {
	Service   string              `json:"service"`
	Condition DependencyCondition `json:"condition"`
}

type Volume struct {
	// Key names the directory that holds the volume on the document's disk.
	// Services that share a volume use the same key.
	Key      string `json:"key"`
	Target   string `json:"target"`
	ReadOnly bool   `json:"readOnly"`
	// CopyFromImage fills a new volume with what the image has at Target,
	// ownership included, as Docker does for volumes but not for bind mounts.
	CopyFromImage bool `json:"copyFromImage"`
}

// HostFile is a file of the Mac that the service gets a copy of at every start.
type HostFile struct {
	Target string       `json:"target"`
	Kind   HostFileKind `json:"kind"`
}

type HostFileKind string

const (
	// HostFileLocalTime has the rules of the Mac's time zone (/etc/localtime).
	HostFileLocalTime HostFileKind = "localtime"
	// HostFileTimeZone has its name (/etc/timezone, which only Linux has).
	HostFileTimeZone HostFileKind = "timezone"
)

type Tmpfs struct {
	Target  string   `json:"target"`
	Options []string `json:"options"`
}

// SecretPlaceholder stands in for a generated secret until a document exists.
func SecretPlaceholder(name string) string { return "@@appifier-secret:" + name + "@@" }
