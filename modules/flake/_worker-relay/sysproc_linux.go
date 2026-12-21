package main

import "syscall"

// The stock Worker must not outlive the agent that relays its output and exit
// code.
func sysProcAttr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
}
