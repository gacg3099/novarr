// NovaGrab.exe - tray launcher for NovaGrab (novagrab.ps1).
// Double-click: starts the PowerShell server hidden, tray icon with
// Open UI / Restart / Open-browser-on-start toggle / Exit.
// Single instance via named mutex. No keys or config embedded;
// reads Port from novagrab-config.ps1 beside the exe (default 8897),
// toggle persisted in novagrab-launcher.ini beside the exe.
// Build: GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags "-H windowsgui -s -w" -o NovaGrab.exe .
package main

import (
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

var (
	user32   = syscall.NewLazyDLL("user32.dll")
	shell32  = syscall.NewLazyDLL("shell32.dll")
	kernel32 = syscall.NewLazyDLL("kernel32.dll")

	procRegisterClassExW    = user32.NewProc("RegisterClassExW")
	procCreateWindowExW     = user32.NewProc("CreateWindowExW")
	procDefWindowProcW      = user32.NewProc("DefWindowProcW")
	procGetMessageW         = user32.NewProc("GetMessageW")
	procTranslateMessage    = user32.NewProc("TranslateMessage")
	procDispatchMessageW    = user32.NewProc("DispatchMessageW")
	procPostQuitMessage     = user32.NewProc("PostQuitMessage")
	procLoadIconW           = user32.NewProc("LoadIconW")
	procCreatePopupMenu     = user32.NewProc("CreatePopupMenu")
	procAppendMenuW         = user32.NewProc("AppendMenuW")
	procTrackPopupMenu      = user32.NewProc("TrackPopupMenu")
	procDestroyMenu         = user32.NewProc("DestroyMenu")
	procSetForegroundWindow = user32.NewProc("SetForegroundWindow")
	procPostMessageW        = user32.NewProc("PostMessageW")
	procGetCursorPos        = user32.NewProc("GetCursorPos")
	procMessageBoxW         = user32.NewProc("MessageBoxW")
	procShellNotifyIconW    = shell32.NewProc("Shell_NotifyIconW")
	procShellExecuteW       = shell32.NewProc("ShellExecuteW")
	procCreateMutexW        = kernel32.NewProc("CreateMutexW")
	procGetModuleHandleW    = kernel32.NewProc("GetModuleHandleW")
)

const (
	wmNull          = 0x0000
	wmDestroy       = 0x0002
	wmContextMenu   = 0x007B
	wmApp           = 0x8000
	wmTrayCallback  = wmApp + 1
	wmLButtonDblClk = 0x0203
	wmRButtonDown   = 0x0204
	wmRButtonUp     = 0x0205
	wsPopup         = 0x80000000

	nimAdd     = 0x00000000
	nimModify  = 0x00000001
	nimDelete  = 0x00000002
	nifMessage = 0x00000001
	nifIcon    = 0x00000002
	nifTip     = 0x00000004

	mfString       = 0x00000000
	mfChecked      = 0x00000008
	mfSeparator    = 0x00000800
	tpmReturnCmd   = 0x00000100
	tpmRightButton = 0x00000002

	idOpenUI        = 1001
	idRestart       = 1002
	idToggleBrowser = 1003
	idOpenFolder    = 1004
	idExit          = 1005

	errorAlreadyExists = 183
	createNoWindow     = 0x08000000
)

type guid struct {
	Data1 uint32
	Data2 uint16
	Data3 uint16
	Data4 [8]byte
}

type notifyIconData struct {
	CbSize           uint32
	HWnd             uintptr
	UID              uint32
	UFlags           uint32
	UCallbackMessage uint32
	HIcon            uintptr
	SzTip            [128]uint16
	DwState          uint32
	DwStateMask      uint32
	SzInfo           [256]uint16
	UTimeout         uint32
	SzInfoTitle      [64]uint16
	DwInfoFlags      uint32
	GuidItem         guid
	HBalloonIcon     uintptr
}

type wndClassEx struct {
	CbSize        uint32
	Style         uint32
	LpfnWndProc   uintptr
	CbClsExtra    int32
	CbWndExtra    int32
	HInstance     uintptr
	HIcon         uintptr
	HCursor       uintptr
	HbrBackground uintptr
	LpszMenuName  *uint16
	LpszClassName *uint16
	HIconSm       uintptr
}

type msg struct {
	HWnd    uintptr
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      struct{ X, Y int32 }
}

type point struct{ X, Y int32 }

var (
	exeDir       string
	port         = 8897
	openOnStart  = true
	hwnd         uintptr
	childMu      sync.Mutex
	child        *exec.Cmd
	logMu        sync.Mutex
	shuttingDown bool
	adopted      bool
	lastMenuAt   time.Time
)

func logLine(s string) {
	logMu.Lock()
	defer logMu.Unlock()
	f, err := os.OpenFile(filepath.Join(exeDir, "novagrab-launcher.log"),
		os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0644)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprintf(f, "%s %s\r\n", time.Now().Format("2006-01-02 15:04:05"), s)
}

func uiURL() string { return fmt.Sprintf("http://127.0.0.1:%d/", port) }

func readPortFromConfig() {
	b, err := os.ReadFile(filepath.Join(exeDir, "novagrab-config.ps1"))
	if err != nil {
		return
	}
	m := regexp.MustCompile(`(?m)^\s*Port\s*=\s*(\d+)`).FindSubmatch(b)
	if m != nil {
		if p, err := strconv.Atoi(string(m[1])); err == nil && p > 0 && p < 65536 {
			port = p
		}
	}
}

func iniPath() string { return filepath.Join(exeDir, "novagrab-launcher.ini") }

func loadIni() {
	b, err := os.ReadFile(iniPath())
	if err != nil {
		return
	}
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(strings.ToLower(line), "openbrowseronstart=") {
			v := strings.ToLower(strings.TrimSpace(strings.SplitN(line, "=", 2)[1]))
			openOnStart = v == "true" || v == "1" || v == "yes"
		}
	}
}

func saveIni() {
	v := "false"
	if openOnStart {
		v = "true"
	}
	_ = os.WriteFile(iniPath(), []byte("[NovaGrab]\r\nOpenBrowserOnStart="+v+"\r\n"), 0644)
}

func serverUp() bool {
	c := &http.Client{Timeout: 2 * time.Second}
	resp, err := c.Get(uiURL())
	if err != nil {
		return false
	}
	resp.Body.Close()
	return true
}

func startServer() {
	childMu.Lock()
	defer childMu.Unlock()
	if child != nil && child.Process != nil {
		return
	}
	script := filepath.Join(exeDir, "novagrab.ps1")
	if _, err := os.Stat(script); err != nil {
		logLine("novagrab.ps1 not found beside NovaGrab.exe")
		messageBox("NovaGrab", "novagrab.ps1 was not found beside NovaGrab.exe.\r\nKeep NovaGrab.exe in the same folder as novagrab.ps1.")
		return
	}
	cmd := exec.Command("powershell.exe",
		"-NoProfile", "-ExecutionPolicy", "Bypass",
		"-WindowStyle", "Hidden", "-File", script)
	cmd.Dir = exeDir
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: createNoWindow}
	if lf, err := os.OpenFile(filepath.Join(exeDir, "novagrab-launcher.log"),
		os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0644); err == nil {
		cmd.Stdout = lf
		cmd.Stderr = lf
		defer lf.Close()
	}
	if err := cmd.Start(); err != nil {
		logLine("could not start PowerShell server: " + err.Error())
		messageBox("NovaGrab", "Could not start the NovaGrab server.\r\nSee novagrab-launcher.log beside NovaGrab.exe.")
		return
	}
	child = cmd
	logLine(fmt.Sprintf("server started pid=%d port=%d", cmd.Process.Pid, port))
	setTip("NovaGrab - starting...")
	go func(c *exec.Cmd) {
		err := c.Wait()
		childMu.Lock()
		wasChild := child == c
		if wasChild {
			child = nil
		}
		childMu.Unlock()
		if wasChild && !shuttingDown {
			logLine(fmt.Sprintf("server exited: %v", err))
			setTip("NovaGrab - stopped (right-click, Restart)")
		}
	}(cmd)
	go func() {
		for i := 0; i < 30; i++ {
			if serverUp() {
				logLine("server answering on " + uiURL())
				setTip("NovaGrab - running on port " + strconv.Itoa(port))
				if openOnStart {
					openBrowser()
				}
				return
			}
			time.Sleep(time.Second)
		}
		logLine("server did not answer within 30s; check novagrab.log")
		setTip("NovaGrab - not answering (see novagrab.log)")
	}()
}

func stopServer() {
	childMu.Lock()
	c := child
	child = nil
	childMu.Unlock()
	if c == nil || c.Process == nil {
		return
	}
	kill := exec.Command("taskkill.exe", "/PID", strconv.Itoa(c.Process.Pid), "/T", "/F")
	kill.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: createNoWindow}
	_ = kill.Run()
	logLine("server stopped")
}

func restartServer() {
	if adopted && child == nil {
		logLine("restart skipped: server was started outside the launcher; stop it manually first")
		messageBox("NovaGrab", "The server was started outside NovaGrab.exe, so the launcher cannot restart it.\r\nStop that PowerShell window first, then use Restart.")
		return
	}
	logLine("restart requested")
	stopServer()
	time.Sleep(500 * time.Millisecond)
	startServer()
}

func openBrowser() {
	url, _ := syscall.UTF16PtrFromString(uiURL())
	op, _ := syscall.UTF16PtrFromString("open")
	procShellExecuteW.Call(0, uintptr(unsafe.Pointer(op)),
		uintptr(unsafe.Pointer(url)), 0, 0, 1) // SW_SHOWNORMAL
}

func openFolder() {
	dir, _ := syscall.UTF16PtrFromString(exeDir)
	op, _ := syscall.UTF16PtrFromString("open")
	procShellExecuteW.Call(0, uintptr(unsafe.Pointer(op)),
		uintptr(unsafe.Pointer(dir)), 0, 0, 1)
}

func messageBox(title, text string) {
	t, _ := syscall.UTF16PtrFromString(title)
	x, _ := syscall.UTF16PtrFromString(text)
	procMessageBoxW.Call(0, uintptr(unsafe.Pointer(x)),
		uintptr(unsafe.Pointer(t)), 0x00000040) // MB_ICONINFORMATION
}

func setTip(tip string) {
	if hwnd == 0 {
		return
	}
	var nid notifyIconData
	nid.CbSize = uint32(unsafe.Sizeof(nid))
	nid.HWnd = hwnd
	nid.UID = 1
	nid.UFlags = nifTip
	copy(nid.SzTip[:], syscall.StringToUTF16(tip))
	procShellNotifyIconW.Call(nimModify, uintptr(unsafe.Pointer(&nid)))
}

func showMenu() {
	// Some shells send both WM_RBUTTONUP and WM_CONTEXTMENU for one
	// click; ignore a second open right after the menu closed.
	if time.Since(lastMenuAt) < 400*time.Millisecond {
		return
	}
	menu, _, _ := procCreatePopupMenu.Call()
	if menu == 0 {
		logLine("tray menu: CreatePopupMenu failed")
		return
	}
	add := func(flags, id uintptr, label string) {
		s, _ := syscall.UTF16PtrFromString(label)
		procAppendMenuW.Call(menu, flags, id, uintptr(unsafe.Pointer(s)))
	}
	add(mfString, idOpenUI, "Open NovaGrab UI")
	add(mfString, idRestart, "Restart server")
	add(mfSeparator, 0, "")
	flags := uintptr(mfString)
	if openOnStart {
		flags |= mfChecked
	}
	add(flags, idToggleBrowser, "Open browser on start")
	add(mfString, idOpenFolder, "Open NovaGrab folder")
	add(mfSeparator, 0, "")
	add(mfString, idExit, "Exit (stops server)")

	var pt point
	procGetCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	// The owner window must be foreground or the menu dismisses
	// instantly; WM_NULL after is the documented tray-menu fix
	// (KB Q135788) so the menu closes cleanly on outside click.
	procSetForegroundWindow.Call(hwnd)
	cmd, _, _ := procTrackPopupMenu.Call(menu,
		tpmReturnCmd|tpmRightButton,
		uintptr(pt.X), uintptr(pt.Y), 0, hwnd, 0)
	procPostMessageW.Call(hwnd, wmNull, 0, 0)
	procDestroyMenu.Call(menu)
	lastMenuAt = time.Now()
	logLine(fmt.Sprintf("tray menu shown at %d,%d cmd=%d", pt.X, pt.Y, cmd))
	switch cmd {
	case idOpenUI:
		openBrowser()
	case idRestart:
		go restartServer()
	case idToggleBrowser:
		openOnStart = !openOnStart
		saveIni()
		logLine(fmt.Sprintf("open browser on start = %v", openOnStart))
	case idOpenFolder:
		openFolder()
	case idExit:
		shuttingDown = true
		stopServer()
		var nid notifyIconData
		nid.CbSize = uint32(unsafe.Sizeof(nid))
		nid.HWnd = hwnd
		nid.UID = 1
		procShellNotifyIconW.Call(nimDelete, uintptr(unsafe.Pointer(&nid)))
		procPostQuitMessage.Call(0)
	}
}

func wndProc(h uintptr, message uint32, wParam, lParam uintptr) uintptr {
	switch message {
	case wmTrayCallback:
		// lParam low word is the mouse message (pre-VERSION_4 shell
		// behaviour); accept both button-down and button-up plus
		// WM_CONTEXTMENU so no Windows version swallows the click.
		switch uint32(lParam) & 0xFFFF {
		case wmLButtonDblClk:
			openBrowser()
		case wmRButtonUp, wmContextMenu:
			showMenu()
		}
		return 0
	case wmContextMenu:
		showMenu()
		return 0
	case wmDestroy:
		procPostQuitMessage.Call(0)
		return 0
	}
	r, _, _ := procDefWindowProcW.Call(h, uintptr(message), wParam, lParam)
	return r
}

func main() {
	// Pin this goroutine to one OS thread for the whole process:
	// the window, its message queue and GetMessage must all live
	// on the thread that created the window. Without this Go may
	// migrate the goroutine and tray clicks post to a queue that
	// nobody pumps (icon/tooltip work, menu never appears).
	runtime.LockOSThread()
	exe, err := os.Executable()
	if err != nil {
		return
	}
	exeDir = filepath.Dir(exe)
	readPortFromConfig()
	loadIni()

	// Single instance: second launch just opens the UI.
	mutexName, _ := syscall.UTF16PtrFromString(`Local\NovaGrabLauncher`)
	_, _, lastErr := procCreateMutexW.Call(0, 0, uintptr(unsafe.Pointer(mutexName)))
	if lastErr != nil && lastErr.(syscall.Errno) == errorAlreadyExists {
		openBrowser()
		return
	}

	hInst, _, _ := procGetModuleHandleW.Call(0)
	className, _ := syscall.UTF16PtrFromString("NovaGrabLauncherClass")
	icon, _, _ := procLoadIconW.Call(0, 32512) // IDI_APPLICATION
	wc := wndClassEx{
		LpfnWndProc:   syscall.NewCallback(wndProc),
		HInstance:     hInst,
		HIcon:         icon,
		LpszClassName: className,
	}
	wc.CbSize = uint32(unsafe.Sizeof(wc))
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))
	winName, _ := syscall.UTF16PtrFromString("NovaGrab")
	h, _, _ := procCreateWindowExW.Call(0,
		uintptr(unsafe.Pointer(className)),
		uintptr(unsafe.Pointer(winName)),
		wsPopup, 0, 0, 0, 0, 0, 0, hInst, 0)
	hwnd = h

	var nid notifyIconData
	nid.CbSize = uint32(unsafe.Sizeof(nid))
	nid.HWnd = hwnd
	nid.UID = 1
	nid.UFlags = nifMessage | nifIcon | nifTip
	nid.UCallbackMessage = wmTrayCallback
	nid.HIcon = icon
	copy(nid.SzTip[:], syscall.StringToUTF16("NovaGrab"))
	procShellNotifyIconW.Call(nimAdd, uintptr(unsafe.Pointer(&nid)))

	logLine("launcher started")
	if serverUp() {
		// Server already running (started manually): adopt, do not double-start.
		adopted = true
		logLine("server already answering; not starting another")
		setTip("NovaGrab - running on port " + strconv.Itoa(port))
		if openOnStart {
			openBrowser()
		}
	} else {
		startServer()
	}

	var m msg
	for {
		r, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 {
			break
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
	logLine("launcher exited")
}
