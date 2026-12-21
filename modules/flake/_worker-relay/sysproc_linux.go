package main

import (
	"errors"
	"syscall"
	"time"
)

// The stock Worker must not outlive the agent that relays its output and exit
// code.
func sysProcAttr() *syscall.SysProcAttr {
	return &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
}

// syscall defines TCP_USER_TIMEOUT for some Linux architectures only; the
// value is the same on all of them.
const tcpUserTimeoutOpt = 0x12

// tcpUserTimeout fails a connection whose sent data stays unacknowledged for
// about as long as keepalive takes to give up on an idle one. Linux sends no
// keepalive probes while data is outstanding, so a write blocked by a network
// split would otherwise wait out the retransmission timeout, 13 to 30 minutes.
// Its signature fits net.Dialer.Control.
func tcpUserTimeout(_, _ string, c syscall.RawConn) error {
	var err error
	cerr := c.Control(func(fd uintptr) {
		err = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_TCP, tcpUserTimeoutOpt, int(userTimeout/time.Millisecond))
	})
	return errors.Join(cerr, err)
}
