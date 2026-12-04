//! Coordinates for a reader of the same canonical mapped row bank.
pub const MappedLayout = extern struct {
    row_directory: u64,
    version_headers: u64,
    row_values: u64,
    key_base: i64,
    row_count: u32,
    version_capacity: u32,
    row_slot_bytes: u32,
    newest_offset: u32,
    version_bytes: u32,
    version_row_link_offset: u32,
    creation_csn_offset: u32,
    deletion_epoch_offset: u32,
    row_stride: u32,
};
