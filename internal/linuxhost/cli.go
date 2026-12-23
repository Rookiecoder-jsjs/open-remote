// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package linuxhost

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
)

const HostUsage = `usage: open-remote host <command> [args]

commands (Linux desktop host daemon):
  login      sign in and bind this Linux machine to an Open Remote account
  logout     sign out and remove saved credentials
  status     show configured server, account and device ID
  probe      probe desktop capture, FFmpeg encoders (VAAPI/NVENC/OpenH264) and audio
  run        run the Linux host daemon (desktop, files, terminal, port mapping)
  install    install and enable the systemd user service (open-remote-host.service)
  uninstall  disable and remove the systemd user service`

func RunCLI(ctx context.Context, args []string) error {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		fmt.Println(HostUsage)
		return nil
	}
	sub, rest := args[0], args[1:]
	switch sub {
	case "login":
		return runLogin(ctx, rest)
	case "logout":
		return runLogout(ctx, rest)
	case "status":
		return runStatus(rest)
	case "probe":
		if runtime.GOOS != "linux" {
			return errors.New("linux host probe is only supported on Linux")
		}
		return runProbe(ctx, rest)
	case "run":
		if runtime.GOOS != "linux" {
			return errors.New("linux host daemon is only supported on Linux")
		}
		return runServe(ctx, rest)
	case "install":
		return runInstall(rest)
	case "uninstall":
		return UninstallUserService()
	default:
		return fmt.Errorf("unknown host command %q\n\n%s", sub, HostUsage)
	}
}

func runLogin(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("host login", flag.ContinueOnError)
	server := fs.String("server", "", "signaling server origin (e.g. https://remote.example.com)")
	user := fs.String("user", "", "account email")
	name := fs.String("name", DefaultDeviceName(), "device display name")
	code := fs.String("code", "", "optional 2FA TOTP/recovery code")
	passwordStdin := fs.Bool("password-stdin", false, "read password from stdin (one line)")
	configFile := fs.String("config", "", "optional config file path")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *server == "" || *user == "" {
		return errors.New("usage: open-remote host login -server <origin> -user <email> [-password-stdin] [-name <hostname>] [-code <2fa>]")
	}
	var password string
	if *passwordStdin {
		line, err := bufio.NewReader(os.Stdin).ReadString('\n')
		if err != nil && !errors.Is(err, io.EOF) {
			return err
		}
		password = strings.TrimRight(line, "\r\n")
	} else {
		fmt.Fprint(os.Stderr, "Password: ")
		line, err := bufio.NewReader(os.Stdin).ReadString('\n')
		if err != nil && !errors.Is(err, io.EOF) {
			return err
		}
		password = strings.TrimRight(line, "\r\n")
	}
	var existingID string
	if prev, err := LoadConfig(*configFile); err == nil {
		existingID = prev.DeviceID
	}
	cfg, err := Login(ctx, *server, *user, password, *name, existingID, *code)
	if err != nil {
		return err
	}
	if err := SaveConfig(*configFile, cfg); err != nil {
		return err
	}
	path := *configFile
	if path == "" {
		path, _ = ConfigPath()
	}
	fmt.Printf("Signed in as %s on %s (device=%s name=%q, saved to %s)\n", cfg.User, cfg.Server, cfg.DeviceID, cfg.DeviceName, path)
	return nil
}

func runLogout(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("host logout", flag.ContinueOnError)
	configFile := fs.String("config", "", "optional config file path")
	if err := fs.Parse(args); err != nil {
		return err
	}
	path := *configFile
	if path == "" {
		var err error
		path, err = ConfigPath()
		if err != nil {
			return err
		}
	}
	if cfg, err := LoadConfig(path); err == nil {
		_ = Logout(ctx, cfg)
	}
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return err
	}
	fmt.Println("Signed out.")
	return nil
}

func runStatus(args []string) error {
	fs := flag.NewFlagSet("host status", flag.ContinueOnError)
	configFile := fs.String("config", "", "optional config file path")
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := LoadConfig(*configFile)
	if err != nil {
		return fmt.Errorf("not configured (%w)", err)
	}
	summary := map[string]any{
		"server":        cfg.Server,
		"user":          cfg.User,
		"deviceId":      cfg.DeviceID,
		"deviceName":    cfg.DeviceName,
		"platform":      "linux",
		"accepts":       cfg.Accepts,
		"fileDirectory": cfg.FileDirectory,
		"signedIn":      cfg.Token != "",
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(summary)
}

func runProbe(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("host probe", flag.ContinueOnError)
	workerPath := fs.String("worker", "", "path to open-remote-linux-worker")
	if err := fs.Parse(args); err != nil {
		return err
	}
	worker, err := FindWorkerBinary(*workerPath)
	if err != nil {
		return err
	}
	report, perr := ProbeWorker(ctx, worker)
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	_ = enc.Encode(report)
	return perr
}

func runServe(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("host run", flag.ContinueOnError)
	configFile := fs.String("config", "", "optional config file path")
	workerPath := fs.String("worker", "", "optional path to open-remote-linux-worker")
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := LoadConfig(*configFile)
	if err != nil {
		return fmt.Errorf("load host config: %w (run `open-remote host login` first)", err)
	}
	return RunDaemon(ctx, cfg, *workerPath)
}

func runInstall(args []string) error {
	fs := flag.NewFlagSet("host install", flag.ContinueOnError)
	binaryPath := fs.String("binary", "", "path to open-remote binary")
	workerPath := fs.String("worker", "", "path to open-remote-linux-worker binary")
	configFile := fs.String("config", "", "optional config file path")
	noStart := fs.Bool("no-start", false, "enable service without starting immediately")
	if err := fs.Parse(args); err != nil {
		return err
	}
	unitPath, err := InstallUserService(*binaryPath, *workerPath, *configFile, !*noStart)
	if err != nil {
		return err
	}
	fmt.Printf("Installed and enabled %s\n", unitPath)
	return nil
}
