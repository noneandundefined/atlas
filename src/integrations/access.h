#pragma once

// Synchronous worker call. All inputs are borrowed NUL-terminated strings.
// NULL indicates missing or invalid access. Wipe the owned result with access_release.
char* access_header(const char* type, const char* id, const char* resource);
void access_release(char* header);
