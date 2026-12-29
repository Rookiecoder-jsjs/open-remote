// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build windows

package winsvc

// The virtual display: a root device for the Virtual Display Driver
// (MttVDD, https://github.com/VirtualDrivers/Virtual-Display-Driver, MIT),
// whose files ship next to the app in vdd\. It stays disabled (an enabled
// MttVDD always shows at least one invisible extended screen); the service
// enables it while a session wants it (the monitor is off or missing) and
// disables it afterwards. Installing asks the user once to trust the
// driver's publisher (SignPath Foundation), so the app does it in the
// foreground (`open-remote service vdd-install`, elevated), never the service.
// Leave other applications' MttVDD devices alone. All instances of the
// driver share one settings file.

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

const (
	vddHardwareID = `Root\MttVDD`
	// OpenRemote's own device: a fixed instance, so Windows keeps its display
	// settings across reinstalls.
	vddInstance = `ROOT\OPENREMOTEVIRTUALDISPLAY\0000`
	// The driver reads its settings file from VDDPATH here.
	vddDriverKey = `SOFTWARE\MikeTheTech\VirtualDisplayDriver`
	// Where OpenRemote records that the device is its own.
	vddRecordKey = `SOFTWARE\OpenRemote\VirtualDisplay`
	vddRebootKey = `SOFTWARE\OpenRemote\VDDPendingRestart`
)

var errForeignVDD = errors.New("another program already owns the Virtual Display Driver (MttVDD)")

var (
	setupapi                              = windows.NewLazySystemDLL("setupapi.dll")
	newdev                                = windows.NewLazySystemDLL("newdev.dll")
	cfgmgr                                = windows.NewLazySystemDLL("cfgmgr32.dll")
	procSetupDiCreateDeviceInfoList       = setupapi.NewProc("SetupDiCreateDeviceInfoList")
	procSetupDiCreateDeviceInfoW          = setupapi.NewProc("SetupDiCreateDeviceInfoW")
	procSetupDiOpenDeviceInfoW            = setupapi.NewProc("SetupDiOpenDeviceInfoW")
	procSetupDiSetDeviceRegistryPropertyW = setupapi.NewProc("SetupDiSetDeviceRegistryPropertyW")
	procSetupDiCallClassInstaller         = setupapi.NewProc("SetupDiCallClassInstaller")
	procSetupDiSetClassInstallParamsW     = setupapi.NewProc("SetupDiSetClassInstallParamsW")
	procSetupDiDestroyDeviceInfoList      = setupapi.NewProc("SetupDiDestroyDeviceInfoList")

	procUpdateDriverForPlugAndPlayDevices = newdev.NewProc("UpdateDriverForPlugAndPlayDevicesW")
	procCMLocateDevNodeW                  = cfgmgr.NewProc("CM_Locate_DevNodeW")
	procCMGetDevNodeStatus                = cfgmgr.NewProc("CM_Get_DevNode_Status")
	procCMDisableDevNode                  = cfgmgr.NewProc("CM_Disable_DevNode")
)

// {4d36e968-e325-11ce-bfc1-08002be10318}
var guidDisplayClass = windows.GUID{Data1: 0x4d36e968, Data2: 0xe325, Data3: 0x11ce, Data4: [8]byte{0xbf, 0xc1, 0x08, 0x00, 0x2b, 0xe1, 0x03, 0x18}}

const (
	difRegisterDevice = 0x19
	difRemove         = 0x05
	difPropertyChange = 0x12
	dicsEnable        = 1
	dicsDisable       = 2
	dicsFlagGlobal    = 1
	spdrpHardwareID   = 1
	digcfPresent      = 2
	dnHasProblem      = 0x400
	cmProbDisabled    = 0x16
	invalidHandle     = ^uintptr(0)
)

type spDevinfoData struct {
	Size      uint32
	ClassGUID windows.GUID
	DevInst   uint32
	Reserved  uintptr
}

type spPropChangeParams struct {
	HeaderSize      uint32
	InstallFunction uint32
	StateChange     uint32
	Scope           uint32
	HwProfile       uint32
}

func wide(s string) *uint16 { p, _ := windows.UTF16PtrFromString(s); return p }

// multiSz encodes one string as a REG_MULTI_SZ.
func multiSz(s string) []byte {
	u := windows.StringToUTF16(s) // with its NUL
	u = append(u, 0)
	return unsafe.Slice((*byte)(unsafe.Pointer(&u[0])), len(u)*2)
}

func vddRecord() bool {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, vddRecordKey, registry.QUERY_VALUE)
	if err != nil {
		return false
	}
	defer k.Close()
	v, _, err := k.GetStringValue("Instance")
	return err == nil && strings.EqualFold(v, vddInstance)
}

func pendingVDDReboot() bool {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, vddRebootKey, registry.QUERY_VALUE)
	if err != nil {
		return false
	}
	k.Close()
	return true
}

func markVDDReboot() error {
	// REG_OPTION_VOLATILE survives application restarts, not a Windows restart.
	var k windows.Handle
	r, _, _ := windows.NewLazySystemDLL("advapi32.dll").NewProc("RegCreateKeyExW").Call(
		uintptr(registry.LOCAL_MACHINE), uintptr(unsafe.Pointer(wide(vddRebootKey))), 0, 0, 1, registry.SET_VALUE, 0, uintptr(unsafe.Pointer(&k)), 0)
	if r != 0 {
		return windows.Errno(r)
	}
	return windows.RegCloseKey(k)
}

func vddBindingReady() bool {
	if _, ok := devnode(); !ok {
		return false
	}
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, `SYSTEM\CurrentControlSet\Enum\`+vddInstance, registry.QUERY_VALUE)
	if err != nil {
		return false
	}
	defer k.Close()
	driver, _, _ := k.GetStringValue("Driver")
	ids, _, _ := k.GetStringsValue("HardwareID")
	return driver != "" && isVDDHardware(ids)
}

func vddHealth() (int, uint32) {
	recorded := vddRecord()
	node, present := devnode()
	bound := false
	var status, problem uint32
	if present {
		if err := windows.CM_Get_DevNode_Status(&status, &problem, windows.DEVINST(node), 0); err != nil {
			return vddCheckFailed, 0
		}
		if status&dnHasProblem == 0 {
			problem = 0
		}
		bound = vddBindingReady()
	}
	return displayHealth(recorded, present, bound, status&windows.DN_STARTED != 0, problem, pendingVDDReboot()), problem
}

func vddPathReady() bool {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, vddDriverKey, registry.QUERY_VALUE)
	if err != nil {
		return false
	}
	defer k.Close()
	dir, _, err := k.GetStringValue("VDDPATH")
	return err == nil && strings.EqualFold(filepath.Clean(dir), vddSettingsDir())
}

func VirtualDisplayInstalled() bool {
	code, _ := vddHealth()
	return code == 0 && vddPathReady()
}

func devnode() (uint32, bool) {
	var node uint32
	r, _, _ := procCMLocateDevNodeW.Call(uintptr(unsafe.Pointer(&node)), uintptr(unsafe.Pointer(wide(vddInstance))), 0)
	return node, r == 0
}

// VirtualDisplayEnabled: the device runs (a screen is there).
func VirtualDisplayEnabled() bool {
	node, ok := devnode()
	if !ok {
		return false
	}
	var status, problem uint32
	r, _, _ := procCMGetDevNodeStatus.Call(uintptr(unsafe.Pointer(&status)), uintptr(unsafe.Pointer(&problem)), uintptr(node), 0)
	return r == 0 && status&dnHasProblem == 0 && status&windows.DN_STARTED != 0
}

func openDevice() (uintptr, *spDevinfoData, error) {
	set, _, err := procSetupDiCreateDeviceInfoList.Call(uintptr(unsafe.Pointer(&guidDisplayClass)), 0)
	if set == invalidHandle {
		return 0, nil, err
	}
	data := &spDevinfoData{Size: uint32(unsafe.Sizeof(spDevinfoData{}))}
	if r, _, err := procSetupDiOpenDeviceInfoW.Call(set, uintptr(unsafe.Pointer(wide(vddInstance))), 0, 0, uintptr(unsafe.Pointer(data))); r == 0 {
		procSetupDiDestroyDeviceInfoList.Call(set)
		return 0, nil, fmt.Errorf("open the virtual display device: %w", err)
	}
	return set, data, nil
}

// SetVirtualDisplay enables or disables the device (as SYSTEM or an
// administrator). [width]×[height] goes first in the settings it reads on
// enabling (its preferred mode).
func SetVirtualDisplay(on bool, width, height int) error {
	return setVirtualDisplay(on, width, height, 1, nil, "")
}

func setVirtualDisplay(on bool, width, height, count int, extraModes [][2]int, gpu string) error {
	if !on {
		// SetupAPI can report a successful property change that only takes
		// effect after reboot (e.g. a DWM veto). Ask PnP directly and verify.
		const cmDisableNoUI, cmDisablePersist = 0x04, 0x08
		if !VirtualDisplayEnabled() {
			return nil
		}
		if node, ok := devnode(); ok {
			if cr, _, _ := procCMDisableDevNode.Call(uintptr(node), cmDisableNoUI|cmDisablePersist); cr == 0 && !VirtualDisplayEnabled() {
				return nil
			}
		}
		// Keep the class installer as a fallback on older systems.
	}
	if on {
		if err := writeVDDSettings(width, height, count, extraModes, gpu); err != nil {
			return err
		}
	}
	set, data, err := openDevice()
	if err != nil {
		return err
	}
	defer procSetupDiDestroyDeviceInfoList.Call(set)
	params := spPropChangeParams{HeaderSize: 8, InstallFunction: difPropertyChange, StateChange: dicsDisable, Scope: dicsFlagGlobal}
	if on {
		params.StateChange = dicsEnable
	}
	if r, _, err := procSetupDiSetClassInstallParamsW.Call(set, uintptr(unsafe.Pointer(data)), uintptr(unsafe.Pointer(&params)), unsafe.Sizeof(params)); r == 0 {
		return fmt.Errorf("class install params: %w", err)
	}
	if r, _, err := procSetupDiCallClassInstaller.Call(difPropertyChange, set, uintptr(unsafe.Pointer(data))); r == 0 {
		return fmt.Errorf("change the virtual display: %w", err)
	}
	if !on && VirtualDisplayEnabled() {
		return errors.New("the virtual display is still enabled after disable")
	}
	return nil
}

func vddSettingsDir() string {
	dir := os.Getenv("ProgramData")
	if dir == "" {
		dir = `C:\ProgramData`
	}
	return filepath.Join(dir, "OpenRemote", "VirtualDisplay")
}

func writeVDDSettings(width, height, count int, extraModes [][2]int, gpu string) error {
	if err := checkVDDOwnership(); err != nil {
		return err
	}
	dir := vddSettingsDir()
	if _, err := os.Stat(dir); err != nil {
		if err := os.MkdirAll(filepath.Dir(dir), 0o755); err != nil {
			return err
		}
		// SYSTEM and administrators may change it; everyone else (the driver
		// runs as LOCAL SERVICE) only reads.
		sd, err := windows.SecurityDescriptorFromString("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FR;;;WD)")
		if err != nil {
			return err
		}
		sa := &windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}
		if err := windows.CreateDirectory(wide(dir), sa); err != nil && !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
			return fmt.Errorf("create %s: %w", dir, err)
		}
	}
	return os.WriteFile(filepath.Join(dir, "vdd_settings.xml"), []byte(vddSettingsXMLWithGPU(width, height, count, extraModes, gpu)), 0o644)
}

// Protect all matching adapters, including disabled devices. Enumeration
// errors must not give permission to rewrite a shared VDD configuration.
func checkVDDOwnership() error {
	set, err := windows.SetupDiGetClassDevsEx(&guidDisplayClass, "", 0, windows.DIGCF_PRESENT, 0, "")
	if err != nil {
		return componentFailure(vddCheckFailed, err)
	}
	defer set.Close()
	for i := 0; ; i++ {
		dev, err := set.EnumDeviceInfo(i)
		if errors.Is(err, windows.ERROR_NO_MORE_ITEMS) {
			return nil
		}
		if err != nil {
			return componentFailure(vddCheckFailed, err)
		}
		prop, err := set.DeviceRegistryProperty(dev, windows.SPDRP_HARDWAREID)
		if errors.Is(err, windows.ERROR_INVALID_DATA) {
			continue
		}
		if err != nil {
			return componentFailure(vddCheckFailed, err)
		}
		ids, ok := prop.([]string)
		if !ok {
			return componentFailure(vddCheckFailed, errors.New("unexpected hardware ID property"))
		}
		if !isVDDHardware(ids) {
			continue
		}
		instance, err := set.DeviceInstanceID(dev)
		if err != nil {
			return componentFailure(vddCheckFailed, err)
		}
		if !strings.EqualFold(instance, vddInstance) {
			return errForeignVDD
		}
	}
}

func checkVDD(inf string) error {
	var process, native uint16
	if windows.IsWow64Process2(windows.CurrentProcess(), &process, &native) == nil && native != 0x8664 {
		return componentFailure(componentArch, errors.New("MttVDD requires x64 Windows"))
	}
	if err := checkVDDOwnership(); err != nil {
		return err
	}
	code, problem := vddHealth()
	if code == componentRestart || code == vddCheckFailed {
		return componentFailure(code, fmt.Errorf("display status %d", problem))
	}
	if code == 0 {
		if vddPathReady() {
			return nil
		}
		code = vddRepair
	}
	if err := verifyDisplayFiles(filepath.Dir(inf)); err != nil {
		return err
	}
	if problem != 0 && problem != cmProbDisabled && problem < 256 {
		code = 1000 + int(problem)
	}
	return componentFailure(code, fmt.Errorf("virtual display not ready (PnP %d)", problem))
}

// installVDD creates the device and installs the driver from inf
// (administrator). The device ends up disabled.
func installVDD(inf string) error {
	pre := checkVDD(inf)
	// Repeated installation must not disturb a live desktop.
	if pre == nil {
		return nil
	}
	code := componentCode(pre)
	if code != vddMissing && code != vddRepair && (code <= 1000 || code > 1255) {
		return pre
	}
	if VirtualDisplayEnabled() {
		return componentFailure(vddBusy, errors.New("virtual display in use"))
	}
	// Keep each verified file open without write/delete sharing until SetupAPI has consumed it.
	for name, digest := range vddPackage {
		file, err := lockVerified(filepath.Join(filepath.Dir(inf), name), digest)
		if err != nil {
			return componentFailure(componentCorrupt, err)
		}
		defer file.Close()
	}
	if err := writeVDDSettings(1920, 1080, 1, nil, ""); err != nil {
		return componentFailure(vddConfigFailed, err)
	}
	k, _, err := registry.CreateKey(registry.LOCAL_MACHINE, vddDriverKey, registry.SET_VALUE)
	if err != nil {
		return componentFailure(vddConfigFailed, err)
	}
	err = k.SetStringValue("VDDPATH", vddSettingsDir())
	k.Close()
	if err != nil {
		return componentFailure(vddConfigFailed, fmt.Errorf("set VDDPATH: %w", err))
	}

	created := false
	if _, ok := devnode(); !ok {
		set, _, err := procSetupDiCreateDeviceInfoList.Call(uintptr(unsafe.Pointer(&guidDisplayClass)), 0)
		if set == invalidHandle {
			return err
		}
		defer procSetupDiDestroyDeviceInfoList.Call(set)
		data := spDevinfoData{Size: uint32(unsafe.Sizeof(spDevinfoData{}))}
		if r, _, err := procSetupDiCreateDeviceInfoW.Call(set, uintptr(unsafe.Pointer(wide(vddInstance))), uintptr(unsafe.Pointer(&guidDisplayClass)), 0, 0, 0, uintptr(unsafe.Pointer(&data))); r == 0 {
			return fmt.Errorf("create the device: %w", err)
		}
		ids := multiSz(vddHardwareID)
		if r, _, err := procSetupDiSetDeviceRegistryPropertyW.Call(set, uintptr(unsafe.Pointer(&data)), spdrpHardwareID, uintptr(unsafe.Pointer(&ids[0])), uintptr(len(ids))); r == 0 {
			return fmt.Errorf("hardware id: %w", err)
		}
		if r, _, err := procSetupDiCallClassInstaller.Call(difRegisterDevice, set, uintptr(unsafe.Pointer(&data))); r == 0 {
			return fmt.Errorf("register the device: %w", err)
		}
		created = true
	}
	var reboot int32
	if r, _, err := procUpdateDriverForPlugAndPlayDevices.Call(0, uintptr(unsafe.Pointer(wide(vddHardwareID))), uintptr(unsafe.Pointer(wide(inf))), 0, uintptr(unsafe.Pointer(&reboot))); r == 0 {
		// Windows may already have the same or a newer driver. Never force
		// downgrade it. Only accept a verified binding on our own node.
		health, _ := vddHealth()
		alreadyBound := errors.Is(err, windows.ERROR_NO_MORE_ITEMS) && vddBindingReady()
		if !alreadyBound {
			if created {
				err = errors.Join(err, removeVDDDevice())
			}
			return componentFailure(vddDriverFailed, fmt.Errorf("install display driver (state %d): %w", health, err))
		}
	}
	rk, _, err := registry.CreateKey(registry.LOCAL_MACHINE, vddRecordKey, registry.SET_VALUE)
	if err == nil {
		err = rk.SetStringValue("Instance", vddInstance)
		rk.Close()
	}
	if err != nil {
		err = componentFailure(vddConfigFailed, fmt.Errorf("record virtual display instance: %w", err))
	}
	if reboot != 0 {
		err = errors.Join(err, componentFailure(componentRestart, errors.Join(errors.New("restart Windows to complete display installation"), markVDDReboot())))
	}
	// Even if recording the instance failed, do not leave a new display active.
	if off := SetVirtualDisplay(false, 0, 0); off != nil {
		return errors.Join(err, componentFailure(vddDisableFailed, off))
	}
	if err != nil {
		return err
	}
	return checkVDD(inf)
}

func removeVDDDevice() error {
	set, data, err := openDevice()
	if err != nil {
		return err
	}
	defer procSetupDiDestroyDeviceInfoList.Call(set)
	if r, _, err := procSetupDiCallClassInstaller.Call(difRemove, set, uintptr(unsafe.Pointer(data))); r == 0 {
		return fmt.Errorf("remove the device: %w", err)
	}
	return nil
}

// uninstallVDD removes OpenRemote's device (the driver package stays in the
// driver store, as Windows keeps it for other devices).
func uninstallVDD() error {
	if !vddRecord() {
		return nil
	}
	if _, ok := devnode(); ok {
		if err := removeVDDDevice(); err != nil {
			return err
		}
	}
	_ = registry.DeleteKey(registry.LOCAL_MACHINE, vddRebootKey)
	return registry.DeleteKey(registry.LOCAL_MACHINE, vddRecordKey)
}
