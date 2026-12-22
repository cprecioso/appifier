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

	"appifier/internal/bundle"
	"appifier/internal/config"
	"appifier/internal/images"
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
	app, err := bundle.Create(ctx, bundle.Support(*support), cfg, result.Manifest, *output)
	if err != nil {
		return err
	}
	fmt.Printf("Built %s\n", app)
	return nil
}

func describe(result *translate.Result) {
	m := result.Manifest
	for _, service := range m.Services {
		fmt.Printf("  %-12s %s\n", service.Name, service.Image.Source)
	}
	internet := "no internet access"
	if m.InternetAccess {
		internet = "internet access"
	}
	fmt.Printf("  shows %s port %d; %d MiB of memory; %s; %s disk sync\n",
		m.Frontend.Service, m.Frontend.Port, m.VM.MemoryMiB, internet, m.DiskSync)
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
