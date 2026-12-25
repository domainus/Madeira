// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// C FFI bridge for Madeira's Unifideck-compatible iroh P2P save sync static library
// (libmadeira_iroh.a). Header: app/Madeira/MadeiraIroh.h.

pub mod archive;
pub mod node;
pub mod pairing;

use std::ffi::{c_char, CStr, CString};
use std::path::PathBuf;
use std::ptr;
use std::sync::Arc;
use std::time::Duration;

use serde_json::json;

use crate::archive::fingerprint_save_dir;
use crate::node::IrohNode;
use crate::pairing::{join_via_pin_exchange, PairingManager, DEFAULT_PAIR_PORT};

pub struct MadeiraIrohHandle {
    rt: tokio::runtime::Runtime,
    node: Arc<IrohNode>,
    pairing: Arc<PairingManager>,
}

fn cstr_to_string(ptr: *const c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("null string argument".to_string());
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map(|s| s.to_string())
        .map_err(|_| "invalid UTF-8 string".to_string())
}

fn write_cstring(slot: *mut *mut c_char, value: &str) {
    if slot.is_null() {
        return;
    }
    let clean = value.replace('\0', " ");
    if let Ok(c) = CString::new(clean) {
        unsafe { *slot = c.into_raw() };
    }
}

fn finish_json<T: serde::Serialize>(
    res: anyhow::Result<T>,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    match res {
        Ok(val) => match serde_json::to_string(&val) {
            Ok(s) => {
                write_cstring(out_json, &s);
                0
            }
            Err(e) => {
                write_cstring(out_error, &format!("serialize response: {e}"));
                1
            }
        },
        Err(e) => {
            write_cstring(out_error, &format!("{e:#}"));
            1
        }
    }
}

#[no_mangle]
pub extern "C" fn madeira_iroh_start(
    data_dir: *const c_char,
    device_name: *const c_char,
    out_error: *mut *mut c_char,
) -> *mut MadeiraIrohHandle {
    let dir = match cstr_to_string(data_dir) {
        Ok(s) if !s.trim().is_empty() => PathBuf::from(s),
        Ok(_) => {
            write_cstring(out_error, "empty data_dir");
            return ptr::null_mut();
        }
        Err(e) => {
            write_cstring(out_error, &e);
            return ptr::null_mut();
        }
    };
    let name = cstr_to_string(device_name).unwrap_or_else(|_| "Madeira".to_string());

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    {
        Ok(r) => r,
        Err(e) => {
            write_cstring(out_error, &format!("tokio runtime: {e}"));
            return ptr::null_mut();
        }
    };

    let started = rt.block_on(async move {
        let node = IrohNode::start(dir, false, 0).await?;
        let pairing = PairingManager::new(node.clone(), name);
        pairing.spawn_discovery_responder().await;
        Ok::<_, anyhow::Error>((node, pairing))
    });

    match started {
        Ok((node, pairing)) => Box::into_raw(Box::new(MadeiraIrohHandle { rt, node, pairing })),
        Err(e) => {
            write_cstring(out_error, &format!("{e:#}"));
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn madeira_iroh_stop(handle: *mut MadeiraIrohHandle) {
    if handle.is_null() {
        return;
    }
    let boxed = unsafe { Box::from_raw(handle) };
    let pairing = boxed.pairing.clone();
    let node = boxed.node.clone();
    boxed.rt.block_on(async move {
        pairing.shutdown().await;
        node.shutdown().await;
    });
    drop(boxed);
}

#[no_mangle]
pub extern "C" fn madeira_iroh_status(
    handle: *const MadeiraIrohHandle,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let st = h.rt.block_on(h.node.status());
    finish_json(Ok(st), out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_create_pairing(
    handle: *const MadeiraIrohHandle,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let res = h.rt.block_on(h.node.create_pairing()).map(|(doc_id, ticket)| {
        json!({ "ok": true, "doc_id": doc_id, "ticket": ticket })
    });
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_join_pairing(
    handle: *const MadeiraIrohHandle,
    ticket: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let ticket_str = match cstr_to_string(ticket) {
        Ok(s) => s,
        Err(e) => {
            write_cstring(out_error, &e);
            return 1;
        }
    };
    let res = h.rt.block_on(h.node.join_pairing(&ticket_str)).map(|doc_id| {
        json!({ "ok": true, "doc_id": doc_id })
    });
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_leave_pairing(
    handle: *const MadeiraIrohHandle,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    match h.rt.block_on(h.node.leave_pairing()) {
        Ok(()) => 0,
        Err(e) => {
            write_cstring(out_error, &format!("{e:#}"));
            1
        }
    }
}

#[no_mangle]
pub extern "C" fn madeira_iroh_discover_peers(
    handle: *const MadeiraIrohHandle,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let res = h
        .rt
        .block_on(h.pairing.discover_peers())
        .map(|peers| json!({ "ok": true, "peers": peers }));
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_open_pin_pairing(
    handle: *const MadeiraIrohHandle,
    ttl_seconds: u32,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let ttl = if ttl_seconds == 0 {
        Duration::from_secs(180)
    } else {
        Duration::from_secs(u64::from(ttl_seconds))
    };
    let res = h
        .rt
        .block_on(h.pairing.open_pin_pairing(None, DEFAULT_PAIR_PORT, Some(ttl)))
        .map(|session| json!({ "ok": true, "session": session }));
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_close_pin_pairing(handle: *const MadeiraIrohHandle) {
    if let Some(h) = unsafe { handle.as_ref() } {
        h.rt.block_on(h.pairing.close_pin_pairing());
    }
}

#[no_mangle]
pub extern "C" fn madeira_iroh_join_pin(
    handle: *const MadeiraIrohHandle,
    host: *const c_char,
    port: u16,
    pin: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let (host_str, pin_str) = match (cstr_to_string(host), cstr_to_string(pin)) {
        (Ok(a), Ok(b)) => (a, b),
        (Err(e), _) | (_, Err(e)) => {
            write_cstring(out_error, &e);
            return 1;
        }
    };
    let target_port = if port == 0 { DEFAULT_PAIR_PORT } else { port };
    let res = h
        .rt
        .block_on(join_via_pin_exchange(&h.node, &host_str, target_port, &pin_str))
        .map(|doc_id| json!({ "ok": true, "doc_id": doc_id }));
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_get_save_info(
    handle: *const MadeiraIrohHandle,
    store: *const c_char,
    game_id: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let (store_s, game_s) = match (cstr_to_string(store), cstr_to_string(game_id)) {
        (Ok(a), Ok(b)) => (a, b),
        (Err(e), _) | (_, Err(e)) => {
            write_cstring(out_error, &e);
            return 1;
        }
    };
    let res = h.rt.block_on(h.node.get_save_info(&store_s, &game_s));
    finish_json(res, out_json, out_error)
}

fn parse_globs_arg(globs_json: *const c_char) -> Result<Vec<String>, String> {
    if globs_json.is_null() {
        return Ok(Vec::new());
    }
    let raw = cstr_to_string(globs_json)?;
    if raw.trim().is_empty() {
        return Ok(Vec::new());
    }
    serde_json::from_str::<Vec<String>>(&raw).map_err(|e| format!("invalid globs json: {e}"))
}

#[no_mangle]
pub extern "C" fn madeira_iroh_push_save(
    handle: *const MadeiraIrohHandle,
    store: *const c_char,
    game_id: *const c_char,
    local_dir: *const c_char,
    device_id: *const c_char,
    include_globs_json: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let (store_s, game_s, dir_s, dev_s, globs) = match (
        cstr_to_string(store),
        cstr_to_string(game_id),
        cstr_to_string(local_dir),
        cstr_to_string(device_id),
        parse_globs_arg(include_globs_json),
    ) {
        (Ok(a), Ok(b), Ok(c), Ok(d), Ok(g)) => (a, b, c, d, g),
        (Err(e), _, _, _, _)
        | (_, Err(e), _, _, _)
        | (_, _, Err(e), _, _)
        | (_, _, _, Err(e), _)
        | (_, _, _, _, Err(e)) => {
            write_cstring(out_error, &e);
            return 1;
        }
    };
    let dir = PathBuf::from(dir_s);
    let res = h
        .rt
        .block_on(h.node.push_save(&store_s, &game_s, &dir, &dev_s, &globs));
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_pull_save(
    handle: *const MadeiraIrohHandle,
    store: *const c_char,
    game_id: *const c_char,
    local_dir: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let (store_s, game_s, dir_s) = match (
        cstr_to_string(store),
        cstr_to_string(game_id),
        cstr_to_string(local_dir),
    ) {
        (Ok(a), Ok(b), Ok(c)) => (a, b, c),
        (Err(e), _, _) | (_, Err(e), _) | (_, _, Err(e)) => {
            write_cstring(out_error, &e);
            return 1;
        }
    };
    let dir = PathBuf::from(dir_s);
    let res = h.rt.block_on(h.node.pull_save(&store_s, &game_s, &dir));
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_list_history(
    handle: *const MadeiraIrohHandle,
    store: *const c_char,
    game_id: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let (store_s, game_s) = match (cstr_to_string(store), cstr_to_string(game_id)) {
        (Ok(a), Ok(b)) => (a, b),
        (Err(e), _) | (_, Err(e)) => {
            write_cstring(out_error, &e);
            return 1;
        }
    };
    let res = h
        .rt
        .block_on(h.node.list_save_history(&store_s, &game_s))
        .map(|versions| json!({ "ok": true, "versions": versions }));
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_restore_save(
    handle: *const MadeiraIrohHandle,
    store: *const c_char,
    game_id: *const c_char,
    archive_hash: *const c_char,
    local_dir: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let (store_s, game_s, hash_s, dir_s) = match (
        cstr_to_string(store),
        cstr_to_string(game_id),
        cstr_to_string(archive_hash),
        cstr_to_string(local_dir),
    ) {
        (Ok(a), Ok(b), Ok(c), Ok(d)) => (a, b, c, d),
        (Err(e), _, _, _) | (_, Err(e), _, _) | (_, _, Err(e), _) | (_, _, _, Err(e)) => {
            write_cstring(out_error, &e);
            return 1;
        }
    };
    let dir = PathBuf::from(dir_s);
    let res = h
        .rt
        .block_on(h.node.restore_save_version(&store_s, &game_s, &hash_s, &dir));
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_run_gc(
    handle: *const MadeiraIrohHandle,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        write_cstring(out_error, "iroh handle is null");
        return 1;
    };
    let res = h.rt.block_on(h.node.run_gc());
    finish_json(res, out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_fingerprint_dir(
    local_dir: *const c_char,
    include_globs_json: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let (dir_s, globs) = match (cstr_to_string(local_dir), parse_globs_arg(include_globs_json)) {
        (Ok(d), Ok(g)) => (d, g),
        (Err(e), _) | (_, Err(e)) => {
            write_cstring(out_error, &e);
            return 1;
        }
    };
    let dir = PathBuf::from(dir_s);
    finish_json(fingerprint_save_dir(&dir, &globs), out_json, out_error)
}

#[no_mangle]
pub extern "C" fn madeira_iroh_string_free(string: *mut c_char) {
    if !string.is_null() {
        unsafe { drop(CString::from_raw(string)) };
    }
}
