package translate

import (
	"context"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"time"

	"appifier/internal/config"
	"appifier/internal/images"
	"appifier/internal/manifest"

	"github.com/compose-spec/compose-go/v2/types"
	"golang.org/x/sys/unix"
)

// Result is a manifest plus what people should know about it.
type Result struct {
	Manifest *manifest.Manifest
	// Notes are differences from Docker that do not prevent the app from working.
	Notes []string
	// DownloadBytes is the compressed size of all images.
	DownloadBytes int64
}

// Translate loads the compose files, checks them and resolves every image. The
// error is an *UnsupportedError when the compose file itself is the problem.
func Translate(ctx context.Context, cfg *config.Config, resolve images.Resolver) (*Result, error) {
	project, unsupported, err := load(ctx, cfg)
	if err != nil {
		return nil, err
	}

	r := &report{}
	for _, attribute := range unsupported {
		r.refuseAttribute(attribute)
	}
	checkProject(r, project)
	order := startOrder(project)
	for _, name := range order {
		checkService(r, project, project.Services[name])
	}
	// Looking images up is slow, and pointless for a file that is refused anyway.
	if len(r.problems) > 0 {
		return nil, &UnsupportedError{r.problems}
	}

	resolved, size, err := resolveImages(ctx, project, order, resolve)
	if err != nil {
		return nil, err
	}

	m := &manifest.Manifest{
		SchemaVersion: manifest.SchemaVersion,
		App: manifest.App{
			Name:              cfg.Name,
			Identifier:        cfg.Identifier,
			Slug:              cfg.Slug(),
			DocumentExtension: cfg.Document.Extension,
			DocumentTypeName:  cfg.Document.TypeName,
		},
		VM:       manifest.VM{CPUs: cfg.CPUs, MemoryMiB: cfg.MemoryMiB},
		DiskSync: manifest.DiskSync(cfg.DiskSync),
		Secrets:  []manifest.Secret{},
	}
	for _, secret := range cfg.Secrets {
		m.Secrets = append(m.Secrets, manifest.Secret(secret))
	}
	for _, name := range order {
		m.Services = append(m.Services, translateService(r, cfg, project, project.Services[name], resolved[name]))
	}
	m.Frontend = chooseFrontend(r, cfg, project)
	checkPorts(r, cfg, project, order, resolved, m.Frontend)
	checkHealthDependencies(r, m)
	checkSecrets(r, cfg, m)
	if len(r.problems) > 0 {
		return nil, &UnsupportedError{r.problems}
	}
	return &Result{Manifest: m, Notes: r.notes, DownloadBytes: size}, nil
}

// startOrder lists services so that each one comes after those it depends on.
func startOrder(project *types.Project) []string {
	var order []string
	seen := map[string]bool{}
	var visit func(name string)
	visit = func(name string) {
		service, ok := project.Services[name]
		if !ok || seen[name] {
			return
		}
		seen[name] = true
		for _, dependency := range service.GetDependencies() {
			visit(dependency)
		}
		order = append(order, name)
	}
	names := project.ServiceNames()
	slices.Sort(names)
	for _, name := range names {
		visit(name)
	}
	return order
}

func resolveImages(ctx context.Context, project *types.Project, order []string, resolve images.Resolver) (map[string]*images.Image, int64, error) {
	resolved := map[string]*images.Image{}
	byReference := map[string]*images.Image{}
	var size int64
	for _, name := range order {
		reference := project.Services[name].Image
		if byReference[reference] == nil {
			image, err := resolve(ctx, reference)
			if err != nil {
				return nil, 0, fmt.Errorf("%s: %w", name, err)
			}
			byReference[reference] = image
			size += image.Size
		}
		resolved[name] = byReference[reference]
	}
	return resolved, size, nil
}

func translateService(r *report, cfg *config.Config, project *types.Project, service types.ServiceConfig, image *images.Image) manifest.Service {
	arguments := commandLine(service, image)
	if len(arguments) == 0 {
		r.refuse(service.Name, "has no command: neither the compose file nor the image sets one")
	}
	return manifest.Service{
		Name:             service.Name,
		Image:            manifest.Image{Reference: image.Pinned, Source: service.Image},
		Hostname:         firstNonEmpty(service.Hostname, service.Name),
		Hostnames:        hostnames(project, service),
		Arguments:        arguments,
		Environment:      environment(cfg, service, image),
		User:             firstNonEmpty(service.User, image.Config.User),
		WorkingDirectory: firstNonEmpty(service.WorkingDir, image.Config.WorkingDir, "/"),
		NoNewPrivileges:  slices.ContainsFunc(service.SecurityOpt, isNoNewPrivileges),
		UseInit:          service.Init != nil && *service.Init,
		SharedMemoryMiB:  max(64, int(service.ShmSize>>20)),
		StopSignal:       stopSignal(r, service, image),
		StopGraceSeconds: seconds(service.StopGracePeriod, 10*time.Second),
		Restart:          restartPolicy(r, service),
		Healthcheck:      healthcheck(service, image),
		DependsOn:        dependencies(project, service),
		Volumes:          volumes(project, service, image),
		Tmpfs:            tmpfs(service),
		HostFiles:        copiedHostFiles(service),
	}
}

// commandLine follows Docker: a new entrypoint also discards the image's command.
func commandLine(service types.ServiceConfig, image *images.Image) []string {
	entrypoint, command := image.Config.Entrypoint, image.Config.Cmd
	if service.Entrypoint != nil {
		entrypoint, command = service.Entrypoint, nil
	}
	if service.Command != nil {
		command = service.Command
	}
	return slices.Concat([]string{}, entrypoint, command)
}

func environment(cfg *config.Config, service types.ServiceConfig, image *images.Image) map[string]string {
	result := map[string]string{}
	for _, pair := range image.Config.Env {
		name, value, _ := strings.Cut(pair, "=")
		result[name] = value
	}
	for name, value := range service.Environment {
		if value == nil {
			// "NAME" without a value passes the shell's variable on. Builds
			// ignore the shell, so there is nothing to pass.
			continue
		}
		if slices.ContainsFunc(cfg.Secrets, func(s config.Secret) bool { return s.Name == name }) {
			result[name] = manifest.SecretPlaceholder(name)
			continue
		}
		result[name] = *value
	}
	return result
}

// hostnames are all the names other containers could use for the service.
func hostnames(project *types.Project, service types.ServiceConfig) []string {
	names := []string{service.Name, service.Hostname, service.ContainerName}
	for _, network := range service.Networks {
		if network != nil {
			names = append(names, network.Aliases...)
		}
	}
	for _, other := range project.Services {
		for _, link := range other.Links {
			if target, alias, ok := strings.Cut(link, ":"); ok && target == service.Name {
				names = append(names, alias)
			}
		}
	}
	slices.Sort(names)
	return slices.DeleteFunc(slices.Compact(names), func(name string) bool { return name == "" })
}

func stopSignal(r *report, service types.ServiceConfig, image *images.Image) string {
	name := strings.ToUpper(firstNonEmpty(service.StopSignal, image.Config.StopSignal, "SIGTERM"))
	if !strings.HasPrefix(name, "SIG") {
		name = "SIG" + name
	}
	if unix.SignalNum(name) == 0 {
		r.refuse(service.Name, "stops with signal %s, which is not supported", strings.TrimPrefix(name, "SIG"))
	}
	return name
}

var onFailure = regexp.MustCompile(`^on-failure(?::(\d+))?$`)

func restartPolicy(r *report, service types.ServiceConfig) manifest.Restart {
	policy := service.Restart
	if policy == "" && service.Deploy != nil && service.Deploy.RestartPolicy != nil {
		deploy := service.Deploy.RestartPolicy
		policy = map[string]string{"none": "no", "on-failure": "on-failure"}[deploy.Condition]
		if policy == "" {
			policy = "always"
		}
		if policy == "on-failure" && deploy.MaxAttempts != nil {
			policy = fmt.Sprintf("on-failure:%d", *deploy.MaxAttempts)
		}
	}
	switch {
	case policy == "" || policy == "no":
		return manifest.Restart{Policy: manifest.RestartNo}
	case policy == "always" || policy == "unless-stopped":
		return manifest.Restart{Policy: manifest.RestartAlways}
	case onFailure.MatchString(policy):
		var limit int
		fmt.Sscanf(policy, "on-failure:%d", &limit)
		return manifest.Restart{Policy: manifest.RestartOnFailure, MaxRetries: limit}
	}
	r.refuse(service.Name, "has an unknown restart policy %q", policy)
	return manifest.Restart{Policy: manifest.RestartNo}
}

// healthcheck merges the compose file's settings over the image's, field by field.
func healthcheck(service types.ServiceConfig, image *images.Image) *manifest.Healthcheck {
	var test []string
	result := manifest.Healthcheck{IntervalSeconds: 30, TimeoutSeconds: 30, Retries: 3}
	if base := image.Config.Healthcheck; base != nil {
		test = base.Test
		override(&result.IntervalSeconds, base.Interval.Seconds())
		override(&result.TimeoutSeconds, base.Timeout.Seconds())
		override(&result.StartPeriodSeconds, base.StartPeriod.Seconds())
		override(&result.Retries, base.Retries)
	}
	if custom := service.HealthCheck; custom != nil {
		if custom.Disable {
			return nil
		}
		if len(custom.Test) > 0 {
			test = custom.Test
		}
		result.IntervalSeconds = seconds(custom.Interval, asDuration(result.IntervalSeconds))
		result.TimeoutSeconds = seconds(custom.Timeout, asDuration(result.TimeoutSeconds))
		result.StartPeriodSeconds = seconds(custom.StartPeriod, asDuration(result.StartPeriodSeconds))
		if custom.Retries != nil {
			override(&result.Retries, int(*custom.Retries))
		}
	}
	if len(test) < 2 {
		return nil // absent, or ["NONE"]
	}
	switch test[0] {
	case "CMD":
		result.Command = test[1:]
	case "CMD-SHELL":
		shell := image.Config.Shell
		if len(shell) == 0 {
			shell = []string{"/bin/sh", "-c"}
		}
		result.Command = slices.Concat(shell, test[1:])
	default:
		return nil
	}
	return &result
}

func dependencies(project *types.Project, service types.ServiceConfig) []manifest.Dependency {
	result := []manifest.Dependency{}
	for name, dependency := range service.DependsOn {
		if _, exists := project.Services[name]; !exists {
			continue // "required: false" on a service that is not enabled
		}
		condition := manifest.DependencyStarted
		switch dependency.Condition {
		case types.ServiceConditionHealthy:
			condition = manifest.DependencyHealthy
		case types.ServiceConditionCompletedSuccessfully:
			condition = manifest.DependencyCompleted
		}
		result = append(result, manifest.Dependency{Service: name, Condition: condition})
	}
	slices.SortFunc(result, func(a, b manifest.Dependency) int { return strings.Compare(a.Service, b.Service) })
	return result
}

func isNoNewPrivileges(option string) bool {
	return option == "no-new-privileges" || option == "no-new-privileges:true" || option == "no-new-privileges=true"
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if value != "" {
			return value
		}
	}
	return ""
}

func override[T int | float64](field *T, value T) {
	if value > 0 {
		*field = value
	}
}

func seconds(value *types.Duration, fallback time.Duration) float64 {
	if value == nil {
		return fallback.Seconds()
	}
	return time.Duration(*value).Seconds()
}

func asDuration(seconds float64) time.Duration {
	return time.Duration(seconds * float64(time.Second))
}
