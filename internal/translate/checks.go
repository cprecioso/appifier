package translate

import (
	"fmt"
	"maps"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"appifier/internal/config"
	"appifier/internal/images"
	"appifier/internal/manifest"

	"github.com/compose-spec/compose-go/v2/types"
)

func checkProject(r *report, project *types.Project) {
	if len(project.Services) == 0 {
		r.refuse("", "there are no services to run")
	}
	for _, name := range slices.Sorted(maps.Keys(project.Volumes)) {
		volume := project.Volumes[name]
		if volume.External {
			r.refuse("", "volume %s is external. All data has to live in the document", name)
		}
		if (volume.Driver != "" && volume.Driver != "local") || len(volume.DriverOpts) > 0 {
			r.refuse("", "volume %s uses a volume driver. All data has to live in the document", name)
		}
	}
	for _, name := range slices.Sorted(maps.Keys(project.Networks)) {
		network := project.Networks[name]
		if network.External {
			r.refuse("", "network %s is external, so the app expects containers that are not in this file", name)
		}
		if network.Driver != "" && network.Driver != "bridge" {
			r.refuse("", "network %s uses the %s driver, which is not supported", name, network.Driver)
		}
	}
}

func checkService(r *report, project *types.Project, service types.ServiceConfig) {
	name := service.Name
	switch {
	case service.Build != nil:
		r.refuse(name, "is built from source. Only published images are supported")
	case service.Image == "":
		r.refuse(name, "has no image")
	}
	if service.Privileged {
		r.refuse(name, "is privileged")
	}
	if service.NetworkMode != "" && service.NetworkMode != "bridge" && service.NetworkMode != "default" {
		r.refuse(name, "uses network_mode %s, which is not supported", service.NetworkMode)
	}
	if service.Platform != "" && service.Platform != images.Platform.String() && !strings.HasPrefix(service.Platform, images.Platform.String()+"/") {
		r.refuse(name, "is pinned to platform %s. Only %s is supported", service.Platform, images.Platform)
	}
	if scale := service.GetScale(); scale != 1 {
		r.refuse(name, "runs %d copies. Only one copy of each service is supported", scale)
	}
	for _, option := range service.SecurityOpt {
		if !isNoNewPrivileges(option) {
			r.refuse(name, "sets security_opt %s, which is not supported", option)
		}
	}
	for _, port := range service.Ports {
		if port.Protocol != "" && port.Protocol != "tcp" {
			r.refuse(name, "publishes %s port %d. Only web pages over TCP can be shown", strings.ToUpper(port.Protocol), port.Target)
		}
	}
	for _, volume := range service.Volumes {
		checkVolume(r, project, name, volume)
	}
}

// chooseFrontend finds the service that serves the page: the configured one, or
// the only service with a published port that no other service depends on.
func chooseFrontend(r *report, cfg *config.Config, project *types.Project) manifest.Frontend {
	if service, port, _ := cfg.FrontendTarget(); service != "" {
		if _, ok := project.Services[service]; !ok {
			r.refuse("", "frontend names service %s, which is not in the compose file", service)
		}
		return manifest.Frontend{Service: service, Port: port}
	}

	needed := map[string]bool{}
	for _, service := range project.Services {
		for dependency := range service.DependsOn {
			needed[dependency] = true
		}
	}
	var all, independent []manifest.Frontend
	for _, name := range slices.Sorted(maps.Keys(project.Services)) {
		for _, port := range publishedPorts(project.Services[name]) {
			candidate := manifest.Frontend{Service: name, Port: port}
			all = append(all, candidate)
			if !needed[name] {
				independent = append(independent, candidate)
			}
		}
	}
	switch {
	case len(all) == 1:
		return all[0]
	case len(independent) == 1:
		return independent[0]
	case len(all) == 0:
		r.refuse("", "no service publishes a port, so there is no web page to show. Set frontend: service:port if there is one")
	default:
		choices := make([]string, len(all))
		for i, candidate := range all {
			choices[i] = fmt.Sprintf("%s:%d", candidate.Service, candidate.Port)
		}
		r.refuse("", "several ports are published (%s). Set frontend: to the one with the web page", strings.Join(choices, ", "))
	}
	return manifest.Frontend{}
}

func publishedPorts(service types.ServiceConfig) []int {
	var ports []int
	for _, port := range service.Ports {
		ports = append(ports, int(port.Target))
	}
	slices.Sort(ports)
	return slices.Compact(ports)
}

// checkPorts refuses services that would fight over a port. They all share the
// network of one virtual machine, unlike in Docker.
func checkPorts(r *report, cfg *config.Config, project *types.Project, order []string, resolved map[string]*images.Image, frontend manifest.Frontend) {
	for _, name := range slices.Sorted(maps.Keys(cfg.Listens)) {
		if _, ok := project.Services[name]; !ok {
			r.refuse("", "listens names service %s, which is not in the compose file", name)
		}
	}
	users := map[int][]string{}
	for _, name := range order {
		for _, port := range internalPorts(cfg, project.Services[name], resolved[name]) {
			users[port] = append(users[port], name)
		}
		for _, port := range publishedPorts(project.Services[name]) {
			if frontend.Service != "" && (name != frontend.Service || port != frontend.Port) {
				r.note("%s publishes port %d, which will not be reachable from the Mac", name, port)
			}
		}
	}
	for _, port := range slices.Sorted(maps.Keys(users)) {
		if services := users[port]; len(services) > 1 {
			r.refuse("", "services %s all use port %d inside their containers. Services share one network here, so each needs its own port. If one of them does not really use it, correct that with listens: in the config",
				strings.Join(services, " and "), port)
		}
	}
}

// internalPorts are the TCP ports a service says it listens on, in the compose
// file or in its image, unless the config knows better.
func internalPorts(cfg *config.Config, service types.ServiceConfig, image *images.Image) []int {
	if ports, ok := cfg.Listens[service.Name]; ok {
		return ports
	}
	ports := publishedPorts(service)
	declared := slices.Concat([]string(service.Expose), slices.Collect(maps.Keys(image.Config.ExposedPorts)))
	for _, entry := range declared {
		text, protocol, _ := strings.Cut(entry, "/")
		if protocol != "" && protocol != "tcp" {
			continue
		}
		first, last, isRange := strings.Cut(text, "-")
		if !isRange {
			last = first
		}
		from, errFrom := strconv.Atoi(first)
		to, errTo := strconv.Atoi(last)
		if errFrom != nil || errTo != nil {
			continue
		}
		for port := from; port <= to; port++ {
			ports = append(ports, port)
		}
	}
	slices.Sort(ports)
	return slices.Compact(ports)
}

func checkHealthDependencies(r *report, m *manifest.Manifest) {
	checked := map[string]bool{}
	for _, service := range m.Services {
		checked[service.Name] = service.Healthcheck != nil
	}
	for _, service := range m.Services {
		for _, dependency := range service.DependsOn {
			if dependency.Condition == manifest.DependencyHealthy && !checked[dependency.Service] {
				r.refuse(service.Name, "waits for %s to be healthy, but %s has no healthcheck", dependency.Service, dependency.Service)
			}
		}
	}
}

var (
	secretName        = regexp.MustCompile(`(?i)(secret|password|passwd|token|_key)`)
	placeholderSecret = regexp.MustCompile(`(?i)^[<\[]?(change[-_ ]?(me|it|this)|generate).*$`)
)

// checkSecrets refuses example values that were never replaced, because every
// copy of the app would share them, and secrets that nothing uses.
func checkSecrets(r *report, cfg *config.Config, m *manifest.Manifest) {
	used := map[string]bool{}
	for _, service := range m.Services {
		for _, name := range slices.Sorted(maps.Keys(service.Environment)) {
			value := service.Environment[name]
			if secretName.MatchString(name) && placeholderSecret.MatchString(value) {
				r.refuse(service.Name, "%s still has the example value %q. Add %s to secrets: to generate one for every document", name, value, name)
			}
		}
		for _, secret := range cfg.Secrets {
			placeholder := manifest.SecretPlaceholder(secret.Name)
			contains := func(text string) bool { return strings.Contains(text, placeholder) }
			if slices.ContainsFunc(service.Arguments, contains) || slices.ContainsFunc(slices.Collect(maps.Values(service.Environment)), contains) {
				used[secret.Name] = true
			}
		}
	}
	for _, secret := range cfg.Secrets {
		if !used[secret.Name] {
			r.refuse("", "secret %s is not used by any service", secret.Name)
		}
	}
}
