#pragma once
#include <stddef.h>
#include <sys/types.h>
#include <sys/clonefile.h>

// libarchive is shipped in the iOS SDK without public C headers.
struct archive;
struct archive_entry;
struct archive *archive_read_new(void);
int archive_read_support_format_zip_seekable(struct archive *);
int archive_read_open_filename(struct archive *, const char *, size_t);
int archive_read_next_header(struct archive *, struct archive_entry **);
const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_pathname_utf8(struct archive_entry *);
unsigned short archive_entry_filetype(struct archive_entry *);
ssize_t archive_read_data(struct archive *, void *, size_t);
int archive_read_data_into_fd(struct archive *, int);
int archive_read_free(struct archive *);
