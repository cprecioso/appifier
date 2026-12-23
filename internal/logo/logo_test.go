package logo

import "testing"

func TestIsLogo(t *testing.T) {
	names := separator.Split("ghcr.io/immich-app/immich-server", -1)
	for file, want := range map[string]bool{
		"www/apple-touch-icon.png":                    true,
		"www/icon.svg":                                true,
		"www/icon-512x512.png":                        true,
		"www/manifest-icon-512.maskable.png":          true,
		"www/android-chrome-192x192.png":              true,
		"www/immich-logo.svg":                         true,
		"www/logo-DWein0XN.svg":                       true,
		"web/.next/static/apple-icon.1wel-hiyafl.png": true,
		"usr/share/nginx/html/favicon.ico":            true,
		"www/logo.svg.gz":                             false,
		"www/immich-logo-inline-dark.C4PioLn8.svg":    false,
		"www/google-logo.svg":                         false,
		"www/edit-icon.svg":                           false,
		"www/immich.png":                              false,
		"usr/share/pixmaps/debian-logo.png":           false,
		"app/node_modules/swagger-ui/favicon.png":     false,
	} {
		if got := isLogo(file, names); got != want {
			t.Errorf("%s: got %v", file, got)
		}
	}
}
