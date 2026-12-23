// appifier turns a Docker Compose file into a Mac app.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"slices"

	"appifier/internal/bundle"
	"appifier/internal/config"
	"appifier/internal/images"
	"appifier/internal/logo"
	"appifier/internal/manifest"
	"appifier/internal/translate"
)

const usage = `usage: appifier build [options] <config.yaml>
       appifier check <config.yaml>

build   make an app from the compose file named in the config
check   only say whether the compose file is supported

options:
`

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	if err := run(ctx, os.Args[1:]); err != nil {
		if !errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(os.Stderr, "error:", err)
		}
		os.Exit(1)
	}
}

func run(ctx context.Context, arguments []string) error {
	flags := flag.NewFlagSet("appifier", flag.ContinueOnError)
	output := flags.String("output", "dist", "folder for the finished app")
	support := flags.String("support", defaultSupport(), "folder with the prebuilt runtime")
	diskSync := flags.String("disk-sync", "", "override disk_sync from the config: full or fsync")
	identity := flags.String("sign", "-", "code signing identity, such as \"Apple Development\", or a name or hash from 'security find-identity -v -p codesigning'; with \"-\" there is none, and the Keychain takes every build for a different app")
	automation := flags.Bool("automation", false, "make a separate test app, named \"... Check\", that scripts can control; never use it for real data")
	flags.Usage = func() {
		fmt.Fprint(flags.Output(), usage)
		flags.PrintDefaults()
	}
	if len(arguments) == 0 {
		flags.Usage()
		return flag.ErrHelp
	}
	command := arguments[0]
	if err := flags.Parse(arguments[1:]); err != nil {
		return flag.ErrHelp
	}
	if (command != "build" && command != "check") || flags.NArg() != 1 {
		flags.Usage()
		return flag.ErrHelp
	}

	cfg, err := config.Load(flags.Arg(0))
	if err != nil {
		return err
	}
	if *automation {
		cfg.UseTestIdentity()
	}
	if *diskSync != "" {
		if err := cfg.SetDiskSync(*diskSync); err != nil {
			return err
		}
	}

	fmt.Printf("Checking %s\n", cfg.Compose[0])
	result, err := translate.Translate(ctx, cfg, images.Resolve)
	if err != nil {
		return err
	}
	describe(result)
	if command == "check" {
		fmt.Println("Supported.")
		return nil
	}

	initImage, err := images.Resolve(ctx, images.InitImageTag)
	if err != nil {
		return err
	}
	result.Manifest.InitImage = initImage.Pinned
	result.Manifest.Automation = *automation
	logos, source := findLogos(ctx, cfg, result.Manifest, *support)
	app, err := bundle.Create(ctx, bundle.Support(*support), cfg, result.Manifest, *output, bundle.Options{Logos: logos, Identity: *identity})
	if err != nil {
		return err
	}
	if app.Logo != "" {
		fmt.Printf("  icon: %s (from %s)\n", filepath.Base(app.Logo), source)
	} else {
		fmt.Printf("  icon: the letter %.1s, because there is no usable logo in %s; `icon: <file>` in the config sets one\n", cfg.Name, source)
	}
	fmt.Printf("Built %s\n", app.Path)
	return nil
}

// findLogos returns files that can be the logo, and where they come from. An app
// without a logo is fine, so problems are only reported.
func findLogos(ctx context.Context, cfg *config.Config, m *manifest.Manifest, support string) (logos []string, source string) {
	if cfg.Icon != "" {
		return []string{cfg.IconPath()}, cfg.Icon
	}
	service := m.Services[slices.IndexFunc(m.Services, func(s manifest.Service) bool { return s.Name == m.Frontend.Service })]
	fmt.Printf("Looking for the logo in %s\n", service.Image.Source)
	logos, err := logo.Find(ctx, service.Image.Reference, filepath.Join(filepath.Dir(support), "logos"))
	if err != nil {
		fmt.Println("  note: could not look for a logo:", err)
	}
	return logos, service.Image.Source
}

func describe(result *translate.Result) {
	m := result.Manifest
	for _, service := range m.Services {
		fmt.Printf("  %-12s %s\n", service.Name, service.Image.Source)
	}
	fmt.Printf("  shows %s port %d; %d MiB of memory; %s disk sync\n",
		m.Frontend.Service, m.Frontend.Port, m.VM.MemoryMiB, m.DiskSync)
	fmt.Printf("  encrypts new documents: %s\n", m.Encryption)
	fmt.Printf("  downloads %d MB on first launch\n", result.DownloadBytes/1_000_000)
	for _, note := range result.Notes {
		fmt.Println("  note:", note)
	}
}

// defaultSupport is build/support when the program is build/bin/appifier.
func defaultSupport() string {
	program, err := os.Executable()
	if err != nil {
		return "build/support"
	}
	return filepath.Join(filepath.Dir(filepath.Dir(program)), "support")
}
