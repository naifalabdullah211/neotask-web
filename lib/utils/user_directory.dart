/// The team directory contains only fields needed to identify colleagues
/// and honor their reminder preference. Full profiles remain private.
Map<String, dynamic> userDirectoryEntry(Map<String, dynamic> profile) {
  return {
    'uid': profile['uid'],
    'name': profile['name'] ?? '',
    'employeeNumber': profile['employeeNumber'] ?? '',
    'role': profile['role'],
    'accountStatus': profile['accountStatus'],
    'remindersEnabled': profile['remindersEnabled'] ?? true,
    if (profile['profilePhotoUrl'] != null)
      'profilePhotoUrl': profile['profilePhotoUrl'],
  };
}
