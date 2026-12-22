package translate

import (
	"fmt"
	"strings"

	"github.com/compose-spec/compose-go/v2/loader"
)

// Problem is one reason why a compose file cannot become an app.
type Problem struct {
	// Service is empty when the problem is not about one service.
	Service string
	Reason  string
}

func (p Problem) String() string {
	if p.Service == "" {
		return p.Reason
	}
	return p.Service + ": " + p.Reason
}

// UnsupportedError carries every problem found, so they can be fixed in one go.
type UnsupportedError struct{ Problems []Problem }

func (e *UnsupportedError) Error() string {
	var text strings.Builder
	text.WriteString("this compose file cannot be turned into an app:")
	for _, problem := range e.Problems {
		text.WriteString("\n  - " + problem.String())
	}
	return text.String()
}

// report collects problems and notes while a project is translated.
type report struct {
	problems []Problem
	notes    []string
}

func (r *report) refuse(service, format string, args ...any) {
	r.problems = append(r.problems, Problem{Service: service, Reason: fmt.Sprintf(format, args...)})
}

func (r *report) note(format string, args ...any) {
	r.notes = append(r.notes, fmt.Sprintf(format, args...))
}

// reasons explains the refusals people are most likely to meet. Attributes that
// are not listed get a generic message.
var reasons = map[string]string{
	"devices":             "uses host devices, which the virtual machine does not have",
	"gpus":                "needs a GPU, which the virtual machine does not have",
	"cap_add":             "asks for extra Linux capabilities (cap_add)",
	"pid":                 "shares process IDs with the host or another service (pid)",
	"ipc":                 "shares memory with the host or another service (ipc)",
	"userns_mode":         "changes the user namespace (userns_mode)",
	"extra_hosts":         "adds host names (extra_hosts), which usually point at the Mac, and services cannot reach it",
	"dns":                 "sets its own DNS servers (dns)",
	"configs":             "uses configs, which are not supported yet",
	"secrets":             "uses compose secrets, which are not supported yet",
	"ulimits":             "sets ulimits, which are not supported yet",
	"sysctls":             "sets sysctls, which are not supported yet",
	"read_only":           "has a read-only file system (read_only), which is not supported yet",
	"volumes_from":        "mounts the volumes of another container (volumes_from), which is not supported",
	"use_api_socket":      "needs the Docker API, and there is no Docker here",
	"provider":            "is run by an external provider, not a container",
	"models":              "uses compose models, which are not supported",
	"deploy.resources":    "reserves special hardware (deploy.resources)",
	"post_start":          "has lifecycle hooks (post_start), which are not supported",
	"pre_start":           "has lifecycle hooks (pre_start), which are not supported",
	"pre_stop":            "has lifecycle hooks (pre_stop), which are not supported",
	"runtime":             "needs a specific container runtime",
	"device_cgroup_rules": "uses host devices, which the virtual machine does not have",
}

func (r *report) refuseAttribute(found loader.UnsupportedAttribute) {
	parts := found.Path.Parts()
	if len(parts) < 3 || parts[0] != "services" {
		r.refuse("", "%s is not supported", found.Path)
		return
	}
	service, attribute := parts[1], strings.Join(parts[2:], ".")
	for name, reason := range reasons {
		if attribute == name || strings.HasPrefix(attribute, name+".") {
			r.refuse(service, "%s", reason)
			return
		}
	}
	r.refuse(service, "uses %s, which is not supported", attribute)
}
