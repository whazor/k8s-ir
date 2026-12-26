//! A trusted launcher supplies a fresh fsopen("bpf") context on standard input.
//! Never install this helper with setuid or file capabilities.
//!
//! Linux requires token creation in the user namespace that owns the BPF filesystem.
//! To use the token, the caller needs the required capabilities in that namespace.
//! Passing the descriptor to a sibling namespace alone grants no such capabilities.

#![forbid(unsafe_code)]

use rustix::mount::{fsconfig_create, fsconfig_set_string};
use std::ffi::CStr;
use std::io;

// Linux limits what the token grants by command, map type, program type and attach type.
// The token does not restrict program bytecode or select a specific target cgroup.
// The launcher must restrict which cgroups the workload can access.
//
// k8s-ir pkg/network/kernel.c uses hash, LRU hash and array maps and seven cgroup hooks.
// libbpf also probes a socket filter with expected_attach_type zero (ingress).
const POLICY: [(&CStr, &CStr); 4] = [
    (
        c"delegate_cmds",
        c"map_create:prog_load:btf_load:link_create",
    ),
    (c"delegate_maps", c"hash:array:lru_hash"),
    (
        c"delegate_progs",
        c"socket_filter:cgroup_sock_addr:cgroup_skb",
    ),
    (
        c"delegate_attachs",
        c"cgroup_inet_ingress:cgroup_inet_egress:\
          cgroup_inet4_connect:cgroup_inet6_connect:\
          cgroup_udp4_sendmsg:cgroup_udp6_sendmsg:\
          cgroup_udp4_recvmsg:cgroup_udp6_recvmsg",
    ),
];

fn main() -> io::Result<()> {
    let mut args = std::env::args_os().skip(1);
    if args.next().as_deref() != Some(std::ffi::OsStr::new("delegate")) || args.next().is_some() {
        return Err(io::Error::other("usage: bpf-token delegate"));
    }
    // This catches wiring mistakes. The inode name cannot identify the filesystem.
    if std::fs::read_link("/proc/self/fd/0")? != std::path::Path::new("anon_inode:[fscontext]") {
        return Err(io::Error::other("expected an fsopen context on stdin"));
    }

    let context = io::stdin();
    for (key, value) in POLICY {
        fsconfig_set_string(&context, key, value)?;
    }
    fsconfig_create(context)?;
    Ok(())
}
