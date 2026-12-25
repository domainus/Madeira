// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Unifideck-compatible iroh P2P save sync (build/iroh-sync-ios, linked as
// libmadeira_iroh.a). Keep in step with build/iroh-sync-ios/src/lib.rs.

#ifndef MADEIRA_IROH_H
#define MADEIRA_IROH_H

#include <stdint.h>

typedef struct MadeiraIrohHandle MadeiraIrohHandle;

/// Starts a persistent iroh node + LAN discovery responder using `data_dir`
/// for node.key, blobs/, docs/, and pair_state.json. Returns NULL on failure
/// with *out_error set (free with madeira_iroh_string_free).
MadeiraIrohHandle *madeira_iroh_start(const char *data_dir,
                                      const char *device_name,
                                      char **out_error);

/// Shuts down the iroh router, PIN pairing listener, and frees the handle.
void madeira_iroh_stop(MadeiraIrohHandle *handle);

/// Returns 0 on success with *out_json set (free with madeira_iroh_string_free);
/// non-zero on failure with *out_error set.
int32_t madeira_iroh_status(const MadeiraIrohHandle *handle,
                            char **out_json,
                            char **out_error);

int32_t madeira_iroh_create_pairing(const MadeiraIrohHandle *handle,
                                    char **out_json,
                                    char **out_error);

int32_t madeira_iroh_join_pairing(const MadeiraIrohHandle *handle,
                                  const char *ticket,
                                  char **out_json,
                                  char **out_error);

int32_t madeira_iroh_leave_pairing(const MadeiraIrohHandle *handle,
                                   char **out_error);

int32_t madeira_iroh_discover_peers(const MadeiraIrohHandle *handle,
                                    char **out_json,
                                    char **out_error);

int32_t madeira_iroh_open_pin_pairing(const MadeiraIrohHandle *handle,
                                      uint32_t ttl_seconds,
                                      char **out_json,
                                      char **out_error);

void madeira_iroh_close_pin_pairing(const MadeiraIrohHandle *handle);

int32_t madeira_iroh_join_pin(const MadeiraIrohHandle *handle,
                              const char *host,
                              uint16_t port,
                              const char *pin,
                              char **out_json,
                              char **out_error);

int32_t madeira_iroh_get_save_info(const MadeiraIrohHandle *handle,
                                   const char *store,
                                   const char *game_id,
                                   char **out_json,
                                   char **out_error);

int32_t madeira_iroh_push_save(const MadeiraIrohHandle *handle,
                               const char *store,
                               const char *game_id,
                               const char *local_dir,
                               const char *device_id,
                               const char *include_globs_json,
                               char **out_json,
                               char **out_error);

int32_t madeira_iroh_pull_save(const MadeiraIrohHandle *handle,
                               const char *store,
                               const char *game_id,
                               const char *local_dir,
                               char **out_json,
                               char **out_error);

int32_t madeira_iroh_list_history(const MadeiraIrohHandle *handle,
                                  const char *store,
                                  const char *game_id,
                                  char **out_json,
                                  char **out_error);

int32_t madeira_iroh_restore_save(const MadeiraIrohHandle *handle,
                                  const char *store,
                                  const char *game_id,
                                  const char *archive_hash,
                                  const char *local_dir,
                                  char **out_json,
                                  char **out_error);

int32_t madeira_iroh_run_gc(const MadeiraIrohHandle *handle,
                            char **out_json,
                            char **out_error);

int32_t madeira_iroh_fingerprint_dir(const char *local_dir,
                                     const char *include_globs_json,
                                     char **out_json,
                                     char **out_error);

void madeira_iroh_string_free(char *string);

#endif
