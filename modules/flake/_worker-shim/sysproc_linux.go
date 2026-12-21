package main

import "syscall"

// The Listener kills the shim, not its child, on cancel timeout; the stock
// Worker must die with it.
func sysProcAttr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
}
