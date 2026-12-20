#include <stdbool.h>

/// Extracts an untrusted ZIP or tar archive into an existing, private, empty directory.
bool evergreen_extract_archive(const char *source, const char *destination, bool tar);
