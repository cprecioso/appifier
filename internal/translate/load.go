// Package translate turns a compose project into a manifest, or explains why it
// cannot.
package translate

import (
	"context"
	"slices"
	"strings"

	"appifier/internal/config"
	"appifier/internal/manifest"

	"github.com/compose-spec/compose-go/v2/cli"
	"github.com/compose-spec/compose-go/v2/loader"
	"github.com/compose-spec/compose-go/v2/schema"
	"github.com/compose-spec/compose-go/v2/tree"
	"github.com/compose-spec/compose-go/v2/types"
)

// supported lists the compose attributes that are translated, or that can be
// ignored without changing how the app behaves. Everything else is refused, so
// an attribute added to the specification later is refused too until someone
// decides what to do with it.
var supported = []string{
	"name", "version", "include",
	"networks", "volumes",
	"services.*.command", "services.*.entrypoint", "services.*.image",
	"services.*.environment", "services.*.env_file", "services.*.extends", "services.*.profiles",
	"services.*.user", "services.*.working_dir", "services.*.init", "services.*.shm_size", "services.*.tmpfs",
	"services.*.security_opt", "services.*.volumes",
	"services.*.healthcheck", "services.*.depends_on", "services.*.restart",
	"services.*.stop_signal", "services.*.stop_grace_period",
	"services.*.ports", "services.*.expose", "services.*.networks", "services.*.links",
	"services.*.hostname", "services.*.container_name", "services.*.platform", "services.*.scale",
	"services.*.deploy.mode", "services.*.deploy.replicas", "services.*.deploy.restart_policy",
	// Reported by their own checks, with better explanations.
	"services.*.network_mode", "services.*.privileged", "services.*.build",

	// No effect here: metadata, developer tools, log routing, or limits that
	// only matter when unrelated containers share a machine.
	"services.*.annotations", "services.*.attach", "services.*.develop", "services.*.labels", "services.*.label_file",
	"services.*.logging", "services.*.pull_policy", "services.*.stdin_open", "services.*.tty",
	"services.*.deploy.labels", "services.*.deploy.update_config", "services.*.deploy.rollback_config",
	"services.*.deploy.resources.limits", "services.*.deploy.resources.reservations.cpus", "services.*.deploy.resources.reservations.memory",
	"services.*.cpus", "services.*.cpu_shares", "services.*.cpu_count", "services.*.cpu_percent", "services.*.cpu_quota", "services.*.cpu_period",
	"services.*.mem_limit", "services.*.mem_reservation", "services.*.memswap_limit", "services.*.mem_swappiness",
	"services.*.pids_limit", "services.*.oom_score_adj",
}

func supportedPaths() []tree.Path {
	return slices.DeleteFunc(slices.Clone(schema.AttributePaths()), func(path tree.Path) bool {
		return !slices.ContainsFunc(supported, func(prefix string) bool {
			return string(path) == prefix || strings.HasPrefix(string(path), prefix+".")
		})
	})
}

// load reads the compose files the way `docker compose` does, except that the
// environment of the current shell is left out so builds are repeatable. The
// files can use ${APPIFIER_URL} where a service has to know its own address.
func load(ctx context.Context, cfg *config.Config) (*types.Project, []loader.UnsupportedAttribute, error) {
	variables := []string{"APPIFIER_URL=" + cfg.URL()}
	for _, secret := range cfg.Secrets {
		variables = append(variables, secret.Name+"="+manifest.SecretPlaceholder(secret.Name))
	}

	var unsupported []loader.UnsupportedAttribute
	paths := cfg.ComposePaths()
	options, err := cli.NewProjectOptions(paths,
		cli.WithEnv(variables),
		cli.WithEnvFiles(), // .env, next to the compose file
		cli.WithDotEnv,
		cli.WithDefaultProfiles(cfg.Profiles...),
		cli.WithResolvedPaths(true),
		cli.WithLoadOptions(loader.WithSupportedAttributes(supportedPaths(), func(found []loader.UnsupportedAttribute) {
			unsupported = found
		})),
	)
	if err != nil {
		return nil, nil, err
	}
	project, err := options.LoadProject(ctx)
	if err != nil {
		return nil, nil, err
	}
	return project, unsupported, nil
}
