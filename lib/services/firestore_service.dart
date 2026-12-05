import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import '../utils/user_directory.dart';
import '../models/user_model.dart';
import '../models/task_model.dart';
import '../models/invitation_model.dart';
import '../models/task_history_model.dart';
import '../models/calendar_event_model.dart';
import '../models/message_model.dart';
import '../models/document_model.dart';
import '../models/meeting_model.dart';
import '../models/contact_model.dart';
import '../models/favorite_model.dart';
import '../models/goal_model.dart';
import '../models/goal_comment_model.dart';
import '../models/criterion_model.dart';
import '../models/criterion_chat_model.dart';
import '../models/poll_model.dart';
import '../models/poll_vote_model.dart';
import '../models/poll_report_model.dart';
import '../models/notification_model.dart';
import '../models/manager_digest_model.dart';
import '../models/manager_idea_model.dart';

/// FirestoreService — REPLACES LocalDbService (Hive) as of this commit.
///
/// This provides an IDENTICAL static method-signature API to the previous
/// LocalDbService, so providers/screens did not need logic rewrites — only
/// the import + class name were swapped.
///
/// Architecture: Firestore's `.snapshots()` are asynchronous streams, but a
/// large amount of existing UI code reads data SYNCHRONOUSLY (e.g.
/// `getAllEmployees()` called directly inside a `build()` method). To
/// preserve that synchronous read pattern while gaining real Firestore
/// cross-device sync, this service keeps an in-memory cache per collection
/// that is kept live via a `.snapshots()` listener. All reads hit the cache
/// (instant, synchronous); all writes go straight to Firestore (the cache
/// then updates itself automatically on the next snapshot event, typically
/// within tens of milliseconds).
///
/// `init()` awaits the FIRST snapshot of every collection before returning,
/// so the app never renders against an empty/uninitialized cache on cold
/// start (mirrors the previous Hive-box-opened-before-runApp guarantee).
///
/// Firestore collections used: users, tasks, invitations, task_history,
/// calendar_imports, calendar_settings (per the documented schema plan).
class FirestoreService {
  static final FirebaseFirestore _db = FirebaseFirestore.instance;

  // ---- In-memory caches (kept live via snapshot listeners) ----
  static List<AppUser> _usersCache = [];
  static List<AppTask> _tasksCache = [];
  static List<Invitation> _invitationsCache = [];
  static List<TaskHistoryEntry> _historyCache = [];
  static List<Map<String, dynamic>> _calendarRawCache = []; // includes userUid
  static final Map<String, String> _icsUrlCache = {};
  static List<ChatMessage> _messagesCache = [];
  static List<DocumentItem> _documentsCache = [];
  static List<MeetingItem> _meetingsCache = [];
  static List<ContactItem> _contactsCache = [];
  static List<FavoriteTask> _favoritesCache = [];
  // Goal/Criteria feature — added ALONGSIDE the existing task system.
  // REBUILT (3-level Goal→Criterion→Chat hierarchy — see goal_model.dart /
  // criterion_model.dart / criterion_chat_model.dart doc comments):
  // `_criteriaCache` is now populated via a Firestore COLLECTION-GROUP
  // listener (`collectionGroup('criteria')`), since Criteria are genuine
  // subcollection documents at `goals/{goalId}/criteria/{criteriaId}`, not
  // a single flat top-level collection any more. This lets
  // `getCriteriaForEmployee`/`getAllCriteria` keep working as simple
  // in-memory filters over one unified cache, exactly as before, without
  // requiring N separate per-goal listeners.
  //
  // Criterion CHAT (goals/{goalId}/criteria/{criteriaId}/chat/{messageId})
  // is deliberately NOT cached here at all — unlike every other
  // collection in this service, it is read directly via a per-criterion
  // Firestore stream opened only while that criterion's chat screen is
  // visible (see watchCriterionChat/sendCriterionChatMessage below). This
  // avoids an unbounded global listener across every chat subcollection in
  // the database, and is safe because the chat UI is never used as a
  // "list all conversations" screen the way tasks/messages are.
  static List<Goal> _goalsCache = [];
  static List<Criterion> _criteriaCache = [];
  // Poll feature ("تصويت") — added ALONGSIDE the existing task/goal system.
  // `_pollsCache` is the top-level `polls` collection. Votes are
  // DELIBERATELY NOT cached the same way (see poll_model.dart doc comment
  // on why they are a per-employee-readable subcollection, not a flat
  // cache every signed-in client would need permission to read in full —
  // that would defeat the secrecy requirement). Votes are read directly
  // per-poll via `watchVotesForPoll`/`watchMyVote`, mirroring the
  // Criterion-chat "not globally cached" precedent above.
  static List<AppPoll> _pollsCache = [];
  static List<AppNotification> _notificationsCache = [];

  // ---- Change signal controllers (mirror Hive's box.watch() pattern) ----
  static final _usersChanges = StreamController<void>.broadcast();
  static final _tasksChanges = StreamController<void>.broadcast();
  static final _invitationsChanges = StreamController<void>.broadcast();
  static final _calendarChanges = StreamController<void>.broadcast();
  static final _messagesChanges = StreamController<void>.broadcast();
  static final _documentsChanges = StreamController<void>.broadcast();
  static final _meetingsChanges = StreamController<void>.broadcast();
  static final _contactsChanges = StreamController<void>.broadcast();
  static final _favoritesChanges = StreamController<void>.broadcast();
  static final _goalsChanges = StreamController<void>.broadcast();
  static final _criteriaChanges = StreamController<void>.broadcast();
  static final _pollsChanges = StreamController<void>.broadcast();
  static final _notificationsChanges = StreamController<void>.broadcast();

  // NOTE: session/identity is now handled entirely by FirebaseAuth
  // (see AuthProvider + FirebaseAuth.instance.authStateChanges()) — this
  // service no longer tracks a locally-cached "currentUid" itself.

  // ---- "manager exists?" signal, readable BEFORE any sign-in ----
  //
  // Under the locked-down Firestore security rules, the `users` collection
  // requires `request.auth != null` to read — but SplashRouter/AuthProvider
  // need to know whether a manager account exists at all *before* anyone is
  // signed in (to decide: show ManagerSetupScreen vs. LoginScreen). This is
  // answered by the tiny public `system/manager_lock` sentinel document.
  // The one-time Spark bootstrap transaction creates it atomically with the
  // manager profile and consumes the hidden setup proof.
  // Fail closed: until Firestore positively confirms that the lock is
  // absent, signed-out users are routed to LoginScreen rather than being
  // offered manager bootstrap.
  static bool _managerLockExists = true;
  static bool get managerLockExists => _managerLockExists;

  static Future<void>? _managerStatusInit;
  static bool _publicInitialized = false;
  static bool _authInitialized = false;
  static final List<StreamSubscription> _authSubscriptions = [];
  static final Map<String, StreamSubscription> _taskHistorySubscriptions = {};
  static final Map<String, List<TaskHistoryEntry>> _taskHistoryParts = {};

  /// Combines independently authorized queries without exposing unrelated
  /// documents to the client. Documents appearing in two queries are merged.
  static void _listenUnion(
    List<Query<Map<String, dynamic>>> queries,
    Completer<void> ready,
    void Function(List<QueryDocumentSnapshot<Map<String, dynamic>>>) onData, {
    required String label,
  }) {
    final parts = List.generate(
      queries.length,
      (_) => <String, QueryDocumentSnapshot<Map<String, dynamic>>>{},
    );
    final loaded = List<bool>.filled(queries.length, false);
    void publish() {
      final merged = <String, QueryDocumentSnapshot<Map<String, dynamic>>>{};
      for (final part in parts) {
        merged.addAll(part);
      }
      onData(merged.values.toList());
      if (loaded.every((item) => item) && !ready.isCompleted) ready.complete();
    }

    for (var index = 0; index < queries.length; index++) {
      final partIndex = index;
      _authSubscriptions.add(
        queries[index].snapshots().listen(
          (snapshot) {
            parts[partIndex]
              ..clear()
              ..addEntries(snapshot.docs.map((doc) => MapEntry(doc.reference.path, doc)));
            loaded[partIndex] = true;
            publish();
          },
          onError: (Object error, StackTrace stack) {
            if (kDebugMode) debugPrint('Firestore $label listener failed: $error');
            parts[partIndex].clear();
            loaded[partIndex] = true;
            publish();
          },
        ),
      );
    }
  }

  /// Employees listen only to the history of tasks they can currently see.
  static void _syncTaskHistory(List<AppTask> tasks) {
    final allowed = tasks.map((task) => task.taskId).toSet();
    for (final id in _taskHistorySubscriptions.keys.toList()) {
      if (!allowed.contains(id)) {
        unawaited(_taskHistorySubscriptions.remove(id)!.cancel());
        _taskHistoryParts.remove(id);
      }
    }
    void publish() {
      _historyCache = _taskHistoryParts.values.expand((part) => part).toList();
      _tasksChanges.add(null);
    }
    for (final id in allowed) {
      if (_taskHistorySubscriptions.containsKey(id)) continue;
      _taskHistorySubscriptions[id] = _db
          .collection('task_history')
          .where('taskId', isEqualTo: id)
          .snapshots()
          .listen(
            (snapshot) {
              if (!_taskHistorySubscriptions.containsKey(id)) return;
              _taskHistoryParts[id] = snapshot.docs
                  .map((doc) => TaskHistoryEntry.fromMap(doc.data()))
                  .toList();
              publish();
            },
            onError: (Object error, StackTrace stack) {
              if (kDebugMode) debugPrint('Firestore task history listener failed: $error');
              _taskHistoryParts.remove(id);
              publish();
            },
          );
    }
    _historyCache = _taskHistoryParts.values.expand((part) => part).toList();
  }

  /// Reads and watches the public manager sentinel without initializing the
  /// invitation listener. This keeps first-run routing fast while retaining
  /// a fail-closed default if Firestore is unreachable.
  static Future<void> initManagerStatus() {
    return _managerStatusInit ??= _startManagerStatusListener();
  }

  static Future<void> _startManagerStatusListener() async {
    final lockDone = Completer<void>();

    _db
        .collection('system')
        .doc('manager_lock')
        .snapshots()
        .listen(
          (snap) {
            _managerLockExists = snap.exists;
            if (!lockDone.isCompleted) lockDone.complete();
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!lockDone.isCompleted) {
              lockDone.completeError(error, stackTrace);
            }
          },
        );

    await lockDone.future.timeout(const Duration(seconds: 8));
  }

  /// Repairs legacy installations where a valid manager profile predates the
  /// public manager sentinel. The transaction is idempotent and the security
  /// rules require the authenticated caller's existing profile to be an
  /// active manager, so an employee cannot claim or manufacture this lock.
  static Future<void> ensureManagerLockForExistingManager(
    String managerUid,
  ) async {
    final lockRef = _db.collection('system').doc('manager_lock');
    await _db.runTransaction((transaction) async {
      final current = await transaction.get(lockRef);
      if (current.exists) return;
      transaction.set(lockRef, {
        'createdBy': managerUid,
        'createdAt': DateTime.now().toIso8601String(),
      });
    });
    _managerLockExists = true;
  }

  /// Creates the first manager without a paid server runtime.
  ///
  /// Firestore Rules, not this client method, are the security boundary:
  /// they compare [setupProof] with the hidden one-time bootstrap document
  /// and require these three writes to succeed atomically.
  static Future<void> bootstrapManagerOnSpark({
    required String uid,
    required String name,
    required String email,
    required String employeeNumber,
    required String setupProof,
  }) async {
    final userRef = _db.collection('users').doc(uid);
    final lockRef = _db.collection('system').doc('manager_lock');
    final bootstrapRef = _db.collection('system').doc('manager_bootstrap');
    final now = DateTime.now().toIso8601String();

    await _db.runTransaction((transaction) async {
      final lock = await transaction.get(lockRef);
      if (lock.exists) {
        throw StateError('Manager already exists');
      }

      transaction.set(userRef, {
        'uid': uid,
        'name': name,
        'email': email,
        'employeeNumber': employeeNumber,
        'role': 'manager',
        'accountStatus': 'active',
        'createdAt': now,
        'soundMessagesEnabled': true,
        'soundTasksEnabled': true,
        'remindersEnabled': true,
        'weeklyCapacityHours': 40,
        'managerWelcomeVersion': 0,
        'bootstrapProof': setupProof,
      });
      transaction.set(_db.collection('user_directory').doc(uid), {
        'uid': uid,
        'name': name,
        'employeeNumber': employeeNumber,
        'role': 'manager',
        'accountStatus': 'active',
        'remindersEnabled': true,
      });
      transaction.set(lockRef, {
        'createdAt': now,
        'createdBy': uid,
      });
      transaction.delete(bootstrapRef);
    });
    _managerLockExists = true;
  }

  /// Removes the consumed capability digest from the manager profile after
  /// the atomic bootstrap transaction. The matching Firestore rule permits
  /// only this single-field deletion by that manager.
  static Future<void> clearManagerBootstrapProof(String uid) async {
    await _db.collection('users').doc(uid).update({
      'bootstrapProof': FieldValue.delete(),
    });
  }

  /// Sets up ONLY the listeners that are safe to run before any user is
  /// signed in. The manager lock is public; a specific invitation can be
  /// read only when its unpredictable token is known. Call once at startup.
  static Future<void> initPublic() async {
    if (_publicInitialized) return;
    await initManagerStatus().timeout(
      const Duration(seconds: 15),
      onTimeout: () {},
    );
    _publicInitialized = true;
  }

  /// Sets up every listener that requires an authenticated session (per the
  /// security rules). Must be called AFTER Firebase Auth sign-in succeeds
  /// (see AuthProvider.login / restoreSession / registerViaInvite) and
  /// BEFORE any UI renders authenticated screens, so synchronous cache
  /// reads (getAllTasks, getAllEmployees, etc.) are warm by then — mirrors
  /// the original single-init() design's guarantee.
  ///
  /// Idempotent within a single signed-in session (returns immediately if
  /// already initialized); call `resetAuthenticatedState()` on sign-out so
  /// the NEXT sign-in (potentially a different account) gets a clean cache
  /// and fresh listeners scoped to the new session.
  static Future<void> initAuthenticated() async {
    if (_authInitialized) return;
    final authUser = FirebaseAuth.instance.currentUser;
    if (authUser == null) return;
    final uid = authUser.uid;
    final userRef = _db.collection('users').doc(uid);
    final ownSnapshot = await userRef.get();
    if (FirebaseAuth.instance.currentUser?.uid != uid) return;
    final ownData = ownSnapshot.data();
    if (ownData == null) {
      _usersCache = [];
      _authInitialized = true;
      return;
    }
    final sessionUser = AppUser.fromMap(ownData);

    // Pending accounts can read their own profile but no team collections.
    // Signing in again after approval initializes the active session below.
    if (sessionUser.accountStatus != AccountStatus.active) {
      final ownReady = Completer<void>();
      _authSubscriptions.add(userRef.snapshots().listen((snapshot) {
        final data = snapshot.data();
        _usersCache = data == null ? [] : [AppUser.fromMap(data)];
        _usersChanges.add(null);
        if (!ownReady.isCompleted) ownReady.complete();
      }, onError: (Object error, StackTrace stack) {
        if (kDebugMode) debugPrint('Firestore own profile listener failed: $error');
        if (!ownReady.isCompleted) ownReady.complete();
      }));
      await ownReady.future.timeout(const Duration(seconds: 15), onTimeout: () {});
      _authInitialized = true;
      return;
    }

    final privileged = sessionUser.hasManagerAccess ||
        sessionUser.role == UserRole.designer;
    final usersDone = Completer<void>();
    final tasksDone = Completer<void>();
    final historyDone = Completer<void>();
    final calendarDone = Completer<void>();
    final icsDone = Completer<void>();
    final messagesDone = Completer<void>();
    final documentsDone = Completer<void>();
    final meetingsDone = Completer<void>();
    final contactsDone = Completer<void>();
    final favoritesDone = Completer<void>();
    final goalsDone = Completer<void>();
    final criteriaDone = Completer<void>();
    final pollsDone = Completer<void>();
    final notificationsDone = Completer<void>();
    final invitationsDone = Completer<void>();

    if (privileged) {
      _listenUnion([_db.collection('users')], usersDone, (docs) {
        _usersCache = docs.map((doc) => AppUser.fromMap(doc.data())).toList();
        _usersChanges.add(null);
      }, label: 'users');
    } else {
      var ownProfile = sessionUser;
      var directory = <AppUser>[];
      var ownLoaded = false;
      var directoryLoaded = false;
      void publishUsers() {
        _usersCache = [
          ownProfile,
          ...directory.where((entry) => entry.uid != uid),
        ];
        _usersChanges.add(null);
        if (ownLoaded && directoryLoaded && !usersDone.isCompleted) {
          usersDone.complete();
        }
      }
      _authSubscriptions.add(userRef.snapshots().listen((snapshot) {
        final data = snapshot.data();
        if (data != null) ownProfile = AppUser.fromMap(data);
        ownLoaded = true;
        publishUsers();
      }, onError: (Object error, StackTrace stack) {
        if (kDebugMode) debugPrint('Firestore own profile listener failed: $error');
        ownLoaded = true;
        publishUsers();
      }));
      _authSubscriptions.add(_db.collection('user_directory').snapshots().listen((snapshot) {
        directory = snapshot.docs.map((doc) => AppUser.fromMap(doc.data())).toList();
        directoryLoaded = true;
        publishUsers();
      }, onError: (Object error, StackTrace stack) {
        if (kDebugMode) debugPrint('Firestore team directory listener failed: $error');
        directory = [];
        directoryLoaded = true;
        publishUsers();
      }));
    }

    final taskCollection = _db.collection('tasks');
    _listenUnion(
      privileged
          ? [taskCollection]
          : [
              taskCollection.where('assignedTo', isEqualTo: uid),
              taskCollection
                  .where('reassignRequestedTo', isEqualTo: uid)
                  .where('reassignRequestedStatus', isEqualTo: 'awaitingNewEmployee'),
            ],
      tasksDone,
      (docs) {
        _tasksCache = docs.map((doc) => AppTask.fromMap(doc.data())).toList();
        if (!privileged) _syncTaskHistory(_tasksCache);
        _tasksChanges.add(null);
      },
      label: 'tasks',
    );

    if (privileged) {
      _listenUnion([_db.collection('task_history')], historyDone, (docs) {
        _historyCache = docs.map((doc) => TaskHistoryEntry.fromMap(doc.data())).toList();
      }, label: 'task history');
    } else {
      historyDone.complete();
    }

    final calendarCollection = _db.collection('calendar_imports');
    _listenUnion(
      [privileged ? calendarCollection : calendarCollection.where('userUid', isEqualTo: uid)],
      calendarDone,
      (docs) {
        _calendarRawCache = docs.map((doc) => doc.data()).toList();
        _calendarChanges.add(null);
      },
      label: 'calendar',
    );

    if (privileged) {
      _listenUnion([_db.collection('calendar_settings')], icsDone, (docs) {
        _icsUrlCache.clear();
        for (final doc in docs) {
          final url = doc.data()['icsUrl'] as String?;
          if (url != null) _icsUrlCache[doc.id] = url;
        }
      }, label: 'calendar settings');
    } else {
      _authSubscriptions.add(_db.collection('calendar_settings').doc(uid).snapshots().listen(
        (snapshot) {
          _icsUrlCache.remove(uid);
          final url = snapshot.data()?['icsUrl'] as String?;
          if (url != null) _icsUrlCache[uid] = url;
          if (!icsDone.isCompleted) icsDone.complete();
        },
        onError: (Object error, StackTrace stack) {
          if (kDebugMode) debugPrint('Firestore calendar settings listener failed: $error');
          if (!icsDone.isCompleted) icsDone.complete();
        },
      ));
    }

    final messageCollection = _db.collection('messages');
    _listenUnion(
      privileged
          ? [messageCollection]
          : [
              messageCollection.where('senderUid', isEqualTo: uid),
              messageCollection.where('recipientUid', isEqualTo: uid),
            ],
      messagesDone,
      (docs) {
        _messagesCache = docs.map((doc) => ChatMessage.fromMap(doc.data())).toList();
        _messagesChanges.add(null);
      },
      label: 'messages',
    );

    _listenUnion([_db.collection('documents')], documentsDone, (docs) {
      _documentsCache = docs.map((doc) => DocumentItem.fromMap(doc.data())).toList();
      _documentsChanges.add(null);
    }, label: 'documents');

    final meetingCollection = _db.collection('meetings');
    _listenUnion(
      privileged
          ? [meetingCollection]
          : [
              meetingCollection.where('createdBy', isEqualTo: uid),
              meetingCollection.where('participantUids', arrayContains: uid),
            ],
      meetingsDone,
      (docs) {
        _meetingsCache = docs.map((doc) => MeetingItem.fromMap(doc.data())).toList();
        _meetingsChanges.add(null);
      },
      label: 'meetings',
    );

    final contactCollection = _db.collection('contacts');
    _listenUnion(
      [privileged ? contactCollection : contactCollection.where('createdBy', isEqualTo: uid)],
      contactsDone,
      (docs) {
        _contactsCache = docs.map((doc) => ContactItem.fromMap(doc.data())).toList();
        _contactsChanges.add(null);
      },
      label: 'contacts',
    );

    final favoriteCollection = _db.collection('favorites');
    _listenUnion(
      [privileged ? favoriteCollection : favoriteCollection.where('userUid', isEqualTo: uid)],
      favoritesDone,
      (docs) {
        _favoritesCache = docs.map((doc) => FavoriteTask.fromMap(doc.data())).toList();
        _favoritesChanges.add(null);
      },
      label: 'favorites',
    );

    _listenUnion([_db.collection('goals')], goalsDone, (docs) {
      _goalsCache = docs.map((doc) => Goal.fromMap(doc.data())).toList();
      _goalsChanges.add(null);
    }, label: 'goals');

    _listenUnion([_db.collectionGroup('criteria')], criteriaDone, (docs) {
      _criteriaCache = docs.map((doc) => Criterion.fromMap(doc.data())).toList();
      _criteriaChanges.add(null);
    }, label: 'criteria');

    final pollCollection = _db.collection('polls');
    _listenUnion(
      [privileged ? pollCollection : pollCollection.where('participantUids', arrayContains: uid)],
      pollsDone,
      (docs) {
        _pollsCache = docs.map((doc) => AppPoll.fromMap(doc.data())).toList();
        _pollsChanges.add(null);
      },
      label: 'polls',
    );

    final notificationCollection = _db.collection('notifications');
    _listenUnion(
      [privileged ? notificationCollection : notificationCollection.where('recipientUid', isEqualTo: uid)],
      notificationsDone,
      (docs) {
        _notificationsCache = docs.map((doc) => AppNotification.fromMap(doc.data())).toList();
        _notificationsChanges.add(null);
      },
      label: 'notifications',
    );

    if (privileged) {
      _listenUnion([_db.collection('invitations')], invitationsDone, (docs) {
        _invitationsCache = docs.map((doc) => Invitation.fromMap(doc.data())).toList();
        _invitationsChanges.add(null);
      }, label: 'invitations');
    } else {
      invitationsDone.complete();
    }

    await Future.wait([
      usersDone.future, tasksDone.future, historyDone.future, calendarDone.future,
      icsDone.future, messagesDone.future, documentsDone.future, meetingsDone.future,
      contactsDone.future, favoritesDone.future, goalsDone.future, criteriaDone.future,
      pollsDone.future, notificationsDone.future, invitationsDone.future,
    ]).timeout(const Duration(seconds: 15), onTimeout: () => []);
    _authInitialized = true;
  }

  /// Tears down every authenticated-session listener and clears the
  /// corresponding caches. Call on sign-out so a subsequent sign-in (by the
  /// same or a different account) starts from a clean, correctly-scoped
  /// state rather than accumulating duplicate listeners or briefly showing
  /// the previous account's cached data.
  static Future<void> resetAuthenticatedState() async {
    final historySubscriptions = _taskHistorySubscriptions.values.toList();
    _taskHistorySubscriptions.clear();
    _taskHistoryParts.clear();
    for (final sub in historySubscriptions) {
      await sub.cancel();
    }
    for (final sub in _authSubscriptions) {
      await sub.cancel();
    }
    _authSubscriptions.clear();
    _usersCache = [];
    _invitationsCache = [];
    _tasksCache = [];
    _historyCache = [];
    _calendarRawCache = [];
    _icsUrlCache.clear();
    _messagesCache = [];
    _documentsCache = [];
    _meetingsCache = [];
    _contactsCache = [];
    _favoritesCache = [];
    _goalsCache = [];
    _criteriaCache = [];
    _pollsCache = [];
    _notificationsCache = [];
    _authInitialized = false;
  }

  // ---------------- MANAGER IDEAS ----------------

  /// Ideas are intentionally streamed directly instead of joining the
  /// global cache: only the manager and the read-only observer open this
  /// small, dedicated surface.
  static Stream<List<ManagerIdea>> watchManagerIdeas() {
    return _db
        .collection('manager_ideas')
        .orderBy('createdAt', descending: true)
        .snapshots()
        .map(
          (snapshot) => snapshot.docs
              .map((doc) => ManagerIdea.fromMap(doc.data()))
              .toList(),
        );
  }

  static Future<void> addManagerIdea({
    required String content,
    required AppUser manager,
    String recordType = 'note',
    String? actionType,
    String? recordTitle,
  }) async {
    final normalizedTitle = recordTitle?.trim();
    final document = _db.collection('manager_ideas').doc();
    final idea = ManagerIdea(
      ideaId: document.id,
      content: content.trim(),
      authorUid: manager.uid,
      authorName: manager.name,
      createdAt: DateTime.now(),
      recordType: recordType,
      actionType: actionType,
      recordTitle: normalizedTitle == null
          ? null
          : normalizedTitle.length > 200
              ? normalizedTitle.substring(0, 200)
              : normalizedTitle,
    );
    await document.set(idea.toMap());
  }

  /// Creates the agent-generated task, its immutable audit entry, and the
  /// linked manager-assistant record in one atomic commit. A partial write
  /// can therefore never leave the history claiming a task exists when the
  /// task document itself was not created.
  static Future<void> saveAgentTaskBundle({
    required AppTask task,
    required TaskHistoryEntry history,
    required ManagerIdea record,
  }) async {
    final batch = _db.batch();
    batch.set(_db.collection('tasks').doc(task.taskId), task.toMap());
    batch.set(
      _db.collection('task_history').doc(history.historyId),
      history.toMap(),
    );
    batch.set(
      _db.collection('manager_ideas').doc(record.ideaId),
      record.toMap(),
    );
    await batch.commit();
  }

  /// Reads from the server (not the live in-memory cache) so the assistant
  /// only reports success after Firestore confirms the task document exists.
  static Future<AppTask?> fetchTaskFromServer(String taskId) async {
    final snapshot = await _db
        .collection('tasks')
        .doc(taskId)
        .get(const GetOptions(source: Source.server));
    final data = snapshot.data();
    return snapshot.exists && data != null ? AppTask.fromMap(data) : null;
  }

  static Stream<AppTask?> watchTask(String taskId) {
    return _db.collection('tasks').doc(taskId).snapshots().map((snapshot) {
      final data = snapshot.data();
      return snapshot.exists && data != null ? AppTask.fromMap(data) : null;
    });
  }

  static Future<void> deleteManagerIdea(String ideaId) async {
    await _db.collection('manager_ideas').doc(ideaId).delete();
  }

  static Stream<bool> watchManagerAgentRule(String ruleId) {
    return _db
        .collection('manager_agent_rules')
        .doc(ruleId)
        .snapshots()
        .map((snapshot) =>
            snapshot.exists && snapshot.data()?['active'] == true);
  }

  static Future<void> deleteManagerIdeaAndRule({
    required String ideaId,
    required String ruleId,
  }) async {
    final batch = _db.batch();
    batch.delete(_db.collection('manager_ideas').doc(ideaId));
    batch.delete(_db.collection('manager_agent_rules').doc(ruleId));
    await batch.commit();
  }

  /// Saves the active rule and its human-readable audit record atomically.
  /// The history can therefore prove which active rule it represents and the
  /// manager can intentionally remove either the record alone or both items.
  static Future<void> saveManagerAgentRuleBundle({
    required String instruction,
    required String title,
    required AppUser manager,
  }) async {
    final normalized = instruction.trim();
    if (normalized.length < 3 || normalized.length > 500) {
      throw ArgumentError('تعليمات الوكيل غير صالحة');
    }
    final titleText = title.trim();
    final normalizedTitle = titleText.isEmpty
        ? normalized.length > 80
            ? normalized.substring(0, 80)
            : normalized
        : titleText.length > 200
            ? titleText.substring(0, 200)
            : titleText;
    final ruleDocument = _db.collection('manager_agent_rules').doc();
    final recordDocument = _db.collection('manager_ideas').doc();
    final record = ManagerIdea(
      ideaId: recordDocument.id,
      content: normalized,
      authorUid: manager.uid,
      authorName: manager.name,
      createdAt: DateTime.now(),
      recordType: 'rule',
      actionType: 'update_agent_rule',
      recordTitle: normalizedTitle,
      ruleId: ruleDocument.id,
    );
    final batch = _db.batch();
    batch.set(ruleDocument, {
      'ruleId': ruleDocument.id,
      'instruction': normalized,
      'createdBy': manager.uid,
      'createdByName': manager.name,
      'createdAt': FieldValue.serverTimestamp(),
      'active': true,
    });
    batch.set(recordDocument, record.toMap());
    await batch.commit();
  }

  static Future<List<String>> loadManagerAgentRules() async {
    final snapshot = await _db
        .collection('manager_agent_rules')
        .where('active', isEqualTo: true)
        .limit(20)
        .get();
    return snapshot.docs
        .map((document) => document.data()['instruction']?.toString().trim() ?? '')
        .where((instruction) => instruction.isNotEmpty)
        .toList(growable: false);
  }

  // ---------------- USERS ----------------
  static Future<void> saveUser(AppUser user) async {
    final profile = user.toMap();
    final batch = _db.batch();
    batch.set(_db.collection('users').doc(user.uid), profile);
    final directoryRef = _db.collection('user_directory').doc(user.uid);
    if (user.accountStatus == AccountStatus.active &&
        (user.role != UserRole.designer || user.hasManagerAccess)) {
      batch.set(directoryRef, userDirectoryEntry(profile));
    } else {
      batch.delete(directoryRef);
    }
    await batch.commit();
  }

  /// Persists only the one-time manager welcome acknowledgement. A partial
  /// update avoids rewriting profile, role, approval, or preference fields.
  static Future<void> updateManagerWelcomeVersion(
    String managerUid,
    int version,
  ) async {
    await _db.collection('users').doc(managerUid).update({
      'managerWelcomeVersion': version,
    });
  }

  /// Appends an audit entry to `password_change_audit` (Part 1 — manager-
  /// driven password reset). Append-only, admin-internal log: WHO changed
  /// the password, FOR WHOM, and WHEN. The password value itself is NEVER
  /// passed to or stored by this method. Not cached/streamed anywhere in
  /// this service — it is a write-only audit trail, not app-facing data.
  static Future<void> logPasswordChange({
    required String changedByUid,
    required String changedByName,
    required String changedForUid,
    required String changedForName,
  }) async {
    await _db.collection('password_change_audit').add({
      'changedByUid': changedByUid,
      'changedByName': changedByName,
      'changedForUid': changedForUid,
      'changedForName': changedForName,
      'timestamp': FieldValue.serverTimestamp(),
    });
  }

  static AppUser? getUser(String uid) {
    for (final u in _usersCache) {
      if (u.uid == uid) return u;
    }
    return null;
  }

  static AppUser? getUserByEmail(String email) {
    for (final u in _usersCache) {
      if (u.email == email) return u;
    }
    return null;
  }

  static List<AppUser> getAllEmployees() {
    return _usersCache
        .where((u) => u.role == UserRole.employee && !u.hasManagerAccess)
        .toList();
  }

  static List<AppUser> getPendingEmployees() {
    return getAllEmployees()
        .where((u) => u.accountStatus == AccountStatus.pendingApproval)
        .toList();
  }

  static AppUser? getManager() {
    for (final u in _usersCache) {
      if (u.role == UserRole.manager && u.hasManagerAccess) return u;
    }
    return null;
  }

  /// All accounts with `role == manager`. The app currently enforces a
  /// single-manager invariant at signup time (see `system/manager_lock`
  /// sentinel in firestore.rules), so today this returns at most one
  /// entry — implemented as a list regardless (rather than reusing
  /// [getManager] alone) so the automatic-reminders feature's "notify
  /// everyone with 'مدير' privilege" requirement is correct-by-construction
  /// even if that invariant is ever relaxed in the future.
  static List<AppUser> getAllManagers() {
    return _usersCache.where((u) => u.hasManagerAccess).toList();
  }

  static Stream<List<AppUser>> watchEmployees() async* {
    yield getAllEmployees();
    yield* _usersChanges.stream.map((_) => getAllEmployees());
  }

  // ---------------- TASKS ----------------
  static Future<void> saveTask(AppTask task) async {
    await _db.collection('tasks').doc(task.taskId).set(task.toMap());
  }

  /// Field-level task update used by employee actions. Keeping these writes
  /// partial prevents an old task document from being silently migrated with
  /// manager-only planning fields during an unrelated employee status change.
  static Future<void> updateTaskFields(
    String taskId,
    Map<String, dynamic> fields,
  ) async {
    await _db.collection('tasks').doc(taskId).update(fields);
  }

  /// Manager-configured weekly capacity used by the workload planner.
  /// Kept as a field-level update so no unrelated profile field is rewritten.
  static Future<void> updateEmployeeWeeklyCapacity(
    String employeeUid,
    double weeklyCapacityHours,
  ) async {
    await _db.collection('users').doc(employeeUid).update({
      'weeklyCapacityHours': weeklyCapacityHours,
    });
  }

  static Future<void> deleteTask(String taskId) async {
    await _db.collection('tasks').doc(taskId).delete();
  }

  /// Marks a single task as viewed by its assigned employee — sets
  /// `viewedByEmployee: true` on the Firestore doc. Mirrors
  /// `markConversationRead` below (single-field update, no composite
  /// index needed).
  static Future<void> markTaskViewed(String taskId) async {
    await _db.collection('tasks').doc(taskId).update({
      'viewedByEmployee': true,
    });
  }

  /// Automatic reminders feature — sets the one-way `remindedAt` guard so
  /// the "due within 24h" employee reminder is never dispatched twice for
  /// the same task. See firestore.rules `tasks/{taskId}` update rule's
  /// dedicated branch for this exact field-pair write.
  static Future<void> markTaskReminded(String taskId) async {
    await _db.collection('tasks').doc(taskId).update({
      'remindedAt': DateTime.now().toIso8601String(),
      'updatedAt': DateTime.now().toIso8601String(),
    });
  }

  /// Automatic reminders feature — sets the one-way `overdueNotifiedAt`
  /// guard so the "task became overdue" manager notification is never
  /// dispatched twice for the same task.
  static Future<void> markTaskOverdueNotified(String taskId) async {
    await _db.collection('tasks').doc(taskId).update({
      'overdueNotifiedAt': DateTime.now().toIso8601String(),
      'updatedAt': DateTime.now().toIso8601String(),
    });
  }

  /// Atomically appends one [ActivityLogEntry] to a task's `activityLog`
  /// array field, via `FieldValue.arrayUnion` — this is a raw single-field
  /// `.update()`, NOT a full-document `.set()` via [saveTask], specifically
  /// so the append is safe under concurrent writes (two clients appending
  /// at nearly the same moment both land, instead of one read-modify-write
  /// silently clobbering the other's entry). Allowed by the employee at
  /// ANY task status per the Part-2 requirement — see the `tasks/{taskId}`
  /// update rule's normal-lifecycle employee branch in firestore.rules,
  /// which allows `activityLog` in its `hasOnly()` field allowlist
  /// unconditionally (not gated on `status`).
  static Future<void> appendTaskActivityLogEntry(
    String taskId,
    ActivityLogEntry entry,
  ) async {
    await _db.collection('tasks').doc(taskId).update({
      'activityLog': FieldValue.arrayUnion([entry.toMap()]),
      'updatedAt': DateTime.now().toIso8601String(),
    });
  }

  static AppTask? getTask(String taskId) {
    for (final t in _tasksCache) {
      if (t.taskId == taskId) return t;
    }
    return null;
  }

  static List<AppTask> getAllTasks() => List.unmodifiable(_tasksCache);

  static List<AppTask> getTasksForEmployee(String uid) {
    return _tasksCache.where((t) => t.assignedTo == uid).toList();
  }

  static List<AppTask> getSubmittedTasks() {
    return _tasksCache.where((t) => t.status == TaskStatus.submitted).toList()
      ..sort(
        (a, b) => (a.submittedAt ?? a.updatedAt).compareTo(
          b.submittedAt ?? b.updatedAt,
        ),
      );
  }

  static Stream<List<AppTask>> watchAllTasks() async* {
    yield getAllTasks();
    yield* _tasksChanges.stream.map((_) => getAllTasks());
  }

  static Stream<List<AppTask>> watchTasksForEmployee(String uid) async* {
    yield getTasksForEmployee(uid);
    yield* _tasksChanges.stream.map((_) => getTasksForEmployee(uid));
  }

  static Stream<List<AppTask>> watchSubmittedTasks() async* {
    yield getSubmittedTasks();
    yield* _tasksChanges.stream.map((_) => getSubmittedTasks());
  }

  /// Batch-deletes every task currently assigned to [employeeUid].
  ///
  /// Used when a manager soft-deletes an employee and chooses to discard
  /// that employee's tasks rather than reassign them.
  static Future<void> deleteAllTasksForEmployee(String employeeUid) async {
    final toDelete = _tasksCache
        .where((t) => t.assignedTo == employeeUid)
        .toList();
    if (toDelete.isEmpty) return;
    final batch = _db.batch();
    for (final t in toDelete) {
      batch.delete(_db.collection('tasks').doc(t.taskId));
    }
    await batch.commit();
  }

  /// Batch-reassigns every task currently assigned to [fromEmployeeUid] over
  /// to [toEmployeeUid], preserving each task's full history/status.
  ///
  /// Used when a manager soft-deletes an employee and chooses to transfer
  /// that employee's tasks to another active employee instead of deleting
  /// them.
  static Future<void> reassignAllTasksForEmployee(
    String fromEmployeeUid,
    String toEmployeeUid,
  ) async {
    final toReassign = _tasksCache
        .where((t) => t.assignedTo == fromEmployeeUid)
        .toList();
    if (toReassign.isEmpty) return;
    final batch = _db.batch();
    for (final t in toReassign) {
      batch.update(_db.collection('tasks').doc(t.taskId), {
        'assignedTo': toEmployeeUid,
        'updatedAt': DateTime.now().toIso8601String(),
      });
    }
    await batch.commit();
  }

  // ---------------- INVITATIONS ----------------
  static Future<void> saveInvitation(Invitation invite) async {
    await _db
        .collection('invitations')
        .doc(invite.token)
        .set(invite.toMap());
  }

  static Invitation? getInvitationByToken(String token) {
    for (final i in _invitationsCache) {
      if (i.token == token) return i;
    }
    return null;
  }

  /// A token is an unguessable document ID. A visitor can read that one
  /// invitation without permission to enumerate the invitations collection.
  static Future<Invitation?> getInvitationByTokenFresh(String token) async {
    final normalized = token.trim();
    if (!RegExp(r'^[a-f0-9-]{36}$').hasMatch(normalized)) return null;
    try {
      final snapshot = await _db
          .collection('invitations')
          .doc(normalized)
          .get(const GetOptions(source: Source.server));
      final data = snapshot.data();
      if (data == null || data['token'] != normalized) return null;
      return Invitation.fromMap(data);
    } catch (_) {
      // The live cache remains a safe fallback for transient connectivity
      // failures after initPublic has already completed.
      return getInvitationByToken(normalized);
    }
  }

  /// Atomically validates and consumes a single-use invite token, then
  /// creates the new employee user in the SAME Firestore transaction.
  ///
  /// This prevents the race condition where two concurrent registration
  /// attempts against the same invite link could otherwise both succeed
  /// (read-then-write without a transaction is not safe for a single-use
  /// token guarantee). Returns null if the token is invalid/already used
  /// or if the email is already registered; otherwise returns the new user.
  static Future<AppUser?> consumeInviteAndRegister({
    required String token,
    required AppUser newUser,
  }) async {
    try {
      final normalized = token.trim();
      if (!RegExp(r'^[a-f0-9-]{36}$').hasMatch(normalized)) return null;
      final inviteRef = _db.collection('invitations').doc(normalized);
      final userRef = _db.collection('users').doc(newUser.uid);
      final registered = await _db.runTransaction<AppUser?>((tx) async {
        final inviteDoc = await tx.get(inviteRef);
        final inviteData = inviteDoc.data();
        if (inviteData == null ||
            inviteData['token'] != normalized ||
            inviteData['status'] != InvitationStatus.pending.name) {
          return null; // already used or invalid
        }

        tx.set(userRef, {...newUser.toMap(), 'invitationToken': normalized});
        tx.update(inviteRef, {
          'status': InvitationStatus.used.name,
          'usedAt': DateTime.now().toIso8601String(),
          'usedByUid': newUser.uid,
        });

        return newUser;
      });
      if (registered != null) {
        // The consumed token is needed only for the rules' atomic check.
        // Approval can also remove it if this best-effort cleanup is delayed.
        try {
          await userRef.update({'invitationToken': FieldValue.delete()});
        } catch (_) {}
      }
      return registered;
    } catch (_) {
      return null;
    }
  }

  static List<Invitation> getAllInvitations() {
    return List<Invitation>.from(_invitationsCache)
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  static Stream<List<Invitation>> watchInvitations() async* {
    yield getAllInvitations();
    yield* _invitationsChanges.stream.map((_) => getAllInvitations());
  }

  // ---------------- TASK HISTORY ----------------
  static Future<void> addHistoryEntry(TaskHistoryEntry entry) async {
    await _db
        .collection('task_history')
        .doc(entry.historyId)
        .set(entry.toMap());
  }

  static List<TaskHistoryEntry> getHistoryForTask(String taskId) {
    return _historyCache.where((h) => h.taskId == taskId).toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }

  // ---------------- GOALS (3-level Goal→Criterion→Chat hierarchy, see
  //      goal_model.dart) ----------------
  static Future<void> saveGoal(Goal goal) async {
    await _db.collection('goals').doc(goal.goalId).set(goal.toMap());
  }

  /// Deletes [goalId] AND cascades to every Criterion subcollection
  /// document under it, AND every chat message subcollection document
  /// under each of those criteria. Firestore does NOT cascade-delete
  /// subcollections automatically when a parent document is deleted — an
  /// orphaned `goals/{goalId}/criteria/*` subtree would otherwise remain
  /// permanently inaccessible (no rule allows reading a criteria
  /// subcollection of a nonexistent goal via the app's normal navigation,
  /// but the documents/storage would still exist).
  static Future<void> deleteGoal(String goalId) async {
    final criteriaSnap = await _db
        .collection('goals')
        .doc(goalId)
        .collection('criteria')
        .get();
    for (final c in criteriaSnap.docs) {
      final chatSnap = await c.reference.collection('chat').get();
      for (final m in chatSnap.docs) {
        await m.reference.delete();
      }
      await c.reference.delete();
    }
    await _db.collection('goals').doc(goalId).delete();
  }

  /// Atomically appends a goal-level comment (see GoalComment doc comment
  /// on why `comments` doubles as this Goal's only event/history log) —
  /// mirrors [appendTaskActivityLogEntry]'s `FieldValue.arrayUnion`
  /// pattern so concurrent commenters never race a read-modify-write.
  static Future<void> appendGoalComment(
    String goalId,
    GoalComment comment,
  ) async {
    await _db.collection('goals').doc(goalId).update({
      'comments': FieldValue.arrayUnion([comment.toMap()]),
      'updatedAt': DateTime.now().toIso8601String(),
    });
  }

  static Goal? getGoal(String goalId) {
    for (final g in _goalsCache) {
      if (g.goalId == goalId) return g;
    }
    return null;
  }

  static List<Goal> getAllGoals() => List.unmodifiable(_goalsCache);

  static Stream<List<Goal>> watchAllGoals() async* {
    yield getAllGoals();
    yield* _goalsChanges.stream.map((_) => getAllGoals());
  }

  // ---------------- CRITERIA (genuine Firestore SUBCOLLECTION of a Goal,
  //      see criterion_model.dart — `goals/{goalId}/criteria/{criteriaId}`,
  //      NOT a flat top-level collection any more) ----------------
  static Future<void> saveCriterion(Criterion criterion) async {
    await _db
        .collection('goals')
        .doc(criterion.goalId)
        .collection('criteria')
        .doc(criterion.criterionId)
        .set(criterion.toMap());
  }

  /// Writes ONLY [employeeUid]'s own entry inside the `employeeStatuses`
  /// map, via a dotted-field update (`employeeStatuses.<uid>`) — this is
  /// what lets firestore.rules validate that a given write touched EXACTLY
  /// one map key, and that key equals the writer's own uid (see
  /// firestore.rules' criteria `allow update` employee branch), and it is
  /// also what makes two employees updating their own status concurrently
  /// non-racing (each write only ever touches its own dotted-field path,
  /// never the whole map).
  static Future<void> updateCriterionEmployeeStatus(
    String goalId,
    String criterionId,
    String employeeUid,
    CriterionStatus status,
  ) async {
    await _db
        .collection('goals')
        .doc(goalId)
        .collection('criteria')
        .doc(criterionId)
        .update({
          'employeeStatuses.$employeeUid': status.name,
          'updatedAt': DateTime.now().toIso8601String(),
        });
  }

  /// Deletes a Criterion AND cascades to every chat message document under
  /// its `chat` subcollection (see [deleteGoal] doc comment — same
  /// orphaned-subcollection concern applies at this level too).
  static Future<void> deleteCriterion(String goalId, String criterionId) async {
    final criterionRef = _db
        .collection('goals')
        .doc(goalId)
        .collection('criteria')
        .doc(criterionId);
    final chatSnap = await criterionRef.collection('chat').get();
    for (final m in chatSnap.docs) {
      await m.reference.delete();
    }
    await criterionRef.delete();
  }

  static Criterion? getCriterion(String criterionId) {
    for (final c in _criteriaCache) {
      if (c.criterionId == criterionId) return c;
    }
    return null;
  }

  static List<Criterion> getAllCriteria() => List.unmodifiable(_criteriaCache);

  static List<Criterion> getCriteriaForGoal(String goalId) {
    return _criteriaCache.where((c) => c.goalId == goalId).toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  /// Criteria can have MULTIPLE assignees — hence list-membership
  /// (`contains`), never `==` equality like the single-assignee
  /// `AppTask.assignedTo` check in `getTasksForEmployee`. This is what
  /// makes "an employee sees ONLY the criteria assigned to them" work,
  /// regardless of which Goal each matching criterion happens to live
  /// under (the underlying cache is populated via a collectionGroup
  /// listener — see initAuthenticated — so this scans across ALL goals).
  static List<Criterion> getCriteriaForEmployee(String uid) {
    return _criteriaCache.where((c) => c.assignees.contains(uid)).toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  static Stream<List<Criterion>> watchAllCriteria() async* {
    yield getAllCriteria();
    yield* _criteriaChanges.stream.map((_) => getAllCriteria());
  }

  static Stream<List<Criterion>> watchCriteriaForGoal(String goalId) async* {
    yield getCriteriaForGoal(goalId);
    yield* _criteriaChanges.stream.map((_) => getCriteriaForGoal(goalId));
  }

  static Stream<List<Criterion>> watchCriteriaForEmployee(String uid) async* {
    yield getCriteriaForEmployee(uid);
    yield* _criteriaChanges.stream.map((_) => getCriteriaForEmployee(uid));
  }

  // ---------------- CRITERION CHAT (genuine Firestore SUBCOLLECTION of a
  //      Criterion — `goals/{goalId}/criteria/{criteriaId}/chat/{messageId}`,
  //      see criterion_chat_model.dart doc comment for why this is a
  //      WHOLLY SEPARATE system from `messages`/ChatMessage) ----------------
  //
  // Deliberately NOT cached in the usual `_xCache` pattern (see the class-
  // level doc comment above `_goalsCache`) — reads/writes here always go
  // straight to Firestore, scoped to a single criterionId's chat screen.
  static CollectionReference<Map<String, dynamic>> _criterionChatRef(
    String goalId,
    String criterionId,
  ) {
    return _db
        .collection('goals')
        .doc(goalId)
        .collection('criteria')
        .doc(criterionId)
        .collection('chat');
  }

  static Future<void> sendCriterionChatMessage({
    required String goalId,
    required String criterionId,
    required CriterionChatMessage message,
  }) async {
    await _criterionChatRef(
      goalId,
      criterionId,
    ).doc(message.messageId).set(message.toMap());
  }

  static Stream<List<CriterionChatMessage>> watchCriterionChat({
    required String goalId,
    required String criterionId,
  }) {
    return _criterionChatRef(goalId, criterionId)
        .orderBy('timestamp')
        .snapshots()
        .map(
          (snap) => snap.docs
              .map((d) => CriterionChatMessage.fromMap(d.id, d.data()))
              .toList(),
        );
  }

  // ---------------- CALENDAR EVENTS (imported, read-only) ----------------
  static Future<void> saveCalendarEvent(
    String userUid,
    CalendarEventItem event,
  ) async {
    await _db.collection('calendar_imports').doc('${userUid}_${event.uid}').set(
      {'userUid': userUid, ...event.toMap()},
    );
  }

  static Future<void> clearCalendarEventsForUser(String userUid) async {
    final batch = _db.batch();
    final toDelete = _calendarRawCache
        .where((m) => m['userUid'] == userUid)
        .toList();
    for (final m in toDelete) {
      final docId = '${userUid}_${m['uid']}';
      batch.delete(_db.collection('calendar_imports').doc(docId));
    }
    if (toDelete.isNotEmpty) {
      await batch.commit();
    }
  }

  static List<CalendarEventItem> getCalendarEventsForUser(String userUid) {
    return _calendarRawCache
        .where((m) => m['userUid'] == userUid)
        .map((m) => CalendarEventItem.fromMap(m))
        .toList()
      ..sort((a, b) => a.start.compareTo(b.start));
  }

  // ---------------- ICS URL PER USER (calendar_settings collection) ----------------
  static Future<void> saveIcsUrl(String userUid, String url) async {
    _icsUrlCache[userUid] = url;
    await _db.collection('calendar_settings').doc(userUid).set({'icsUrl': url});
  }

  static String? getIcsUrl(String userUid) => _icsUrlCache[userUid];

  // ---------------- MESSAGES (chat: general DM + per-task threads) ----------------
  static Future<void> saveMessage(ChatMessage message) async {
    await _db
        .collection('messages')
        .doc(message.messageId)
        .set(message.toMap());
  }

  /// All messages belonging to [conversationId] (either a
  /// `ChatMessage.generalConversationId(...)` or
  /// `ChatMessage.taskConversationId(...)` value), sorted by time.
  ///
  /// Deliberately a single-field `==` filter (no `orderBy`) to avoid any
  /// Firestore composite-index requirement — sorting is done in memory,
  /// consistent with `getHistoryForTask` / `getAllInvitations` above.
  static List<ChatMessage> getMessagesForConversation(String conversationId) {
    return _messagesCache
        .where((m) => m.conversationId == conversationId)
        .toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }

  static Stream<List<ChatMessage>> watchMessagesForConversation(
    String conversationId,
  ) async* {
    yield getMessagesForConversation(conversationId);
    yield* _messagesChanges.stream.map(
      (_) => getMessagesForConversation(conversationId),
    );
  }

  /// UNSCOPED — every message in every conversation, regardless of sender/
  /// recipient. Added specifically for the read-only `designer` role's
  /// "1-a" requirement (read literally everything, chat content included)
  /// — no other existing call site needs this, since every other screen
  /// is scoped to a specific participant's own conversations. Safe to add
  /// with no query cost: `_messagesCache` already holds every message in
  /// memory (see the unfiltered `.collection('messages').snapshots()`
  /// listener in `initSession()` above) — this simply exposes it without
  /// the sender/recipient filter `getLatestMessagesForUser` applies.
  static List<ChatMessage> getAllLatestConversations() {
    final byConversation = <String, ChatMessage>{};
    for (final m in _messagesCache) {
      final existing = byConversation[m.conversationId];
      if (existing == null || m.timestamp.isAfter(existing.timestamp)) {
        byConversation[m.conversationId] = m;
      }
    }
    return byConversation.values.toList()
      ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
  }

  static Stream<List<ChatMessage>> watchAllLatestConversations() async* {
    yield getAllLatestConversations();
    yield* _messagesChanges.stream.map((_) => getAllLatestConversations());
  }

  /// Latest message per conversation the given [userUid] participates in
  /// (as sender or recipient) — used to build conversation-list previews
  /// (e.g. the manager's per-employee chat list).
  static List<ChatMessage> getLatestMessagesForUser(String userUid) {
    final byConversation = <String, ChatMessage>{};
    for (final m in _messagesCache) {
      if (m.senderUid != userUid && m.recipientUid != userUid) continue;
      final existing = byConversation[m.conversationId];
      if (existing == null || m.timestamp.isAfter(existing.timestamp)) {
        byConversation[m.conversationId] = m;
      }
    }
    return byConversation.values.toList()
      ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
  }

  static Stream<List<ChatMessage>> watchLatestMessagesForUser(
    String userUid,
  ) async* {
    yield getLatestMessagesForUser(userUid);
    yield* _messagesChanges.stream.map(
      (_) => getLatestMessagesForUser(userUid),
    );
  }

  /// Number of unread messages in [conversationId] addressed to [userUid]
  /// (i.e. `recipientUid == userUid && readAt == null`).
  static int getUnreadCountForConversation(
    String conversationId,
    String userUid,
  ) {
    return _messagesCache
        .where(
          (m) =>
              m.conversationId == conversationId &&
              m.recipientUid == userUid &&
              m.readAt == null,
        )
        .length;
  }

  /// Total unread messages across ALL of [userUid]'s conversations — used
  /// for the bottom-nav badge.
  static int getTotalUnreadCountForUser(String userUid) {
    return _messagesCache
        .where((m) => m.recipientUid == userUid && m.readAt == null)
        .length;
  }

  static Stream<int> watchTotalUnreadCountForUser(String userUid) async* {
    yield getTotalUnreadCountForUser(userUid);
    yield* _messagesChanges.stream.map(
      (_) => getTotalUnreadCountForUser(userUid),
    );
  }

  /// Marks every unread message in [conversationId] addressed to [userUid]
  /// as read.
  static Future<void> markConversationRead(
    String conversationId,
    String userUid,
  ) async {
    final unread = _messagesCache
        .where(
          (m) =>
              m.conversationId == conversationId &&
              m.recipientUid == userUid &&
              m.readAt == null,
        )
        .toList();
    if (unread.isEmpty) return;
    final batch = _db.batch();
    final now = DateTime.now();
    for (final m in unread) {
      batch.update(_db.collection('messages').doc(m.messageId), {
        'readAt': now.toIso8601String(),
      });
    }
    await batch.commit();
  }

  // ---------------- DOCUMENTS (shared library, manager + employee) ----------------
  static Future<void> saveDocument(DocumentItem doc) async {
    await _db.collection('documents').doc(doc.documentId).set(doc.toMap());
  }

  static Future<void> saveDocumentWithRevision(
    DocumentItem document,
    DocumentRevision revision,
  ) async {
    final documentRef = _db.collection('documents').doc(document.documentId);
    final revisionRef = documentRef
        .collection('versions')
        .doc(revision.revisionId);
    final batch = _db.batch();
    batch.set(documentRef, document.toMap());
    batch.set(revisionRef, revision.toMap());
    await batch.commit();
  }

  static Stream<List<DocumentRevision>> watchDocumentRevisions(
    String documentId,
  ) {
    return _db
        .collection('documents')
        .doc(documentId)
        .collection('versions')
        .snapshots()
        .map((snapshot) {
          final items = snapshot.docs
              .map((doc) => DocumentRevision.fromMap(doc.data()))
              .toList();
          items.sort((a, b) => b.version.compareTo(a.version));
          return items;
        });
  }

  static Future<void> saveDocumentComment(DocumentComment comment) async {
    await _db
        .collection('documents')
        .doc(comment.documentId)
        .collection('comments')
        .doc(comment.commentId)
        .set(comment.toMap());
  }

  static Stream<List<DocumentComment>> watchDocumentComments(
    String documentId,
  ) {
    return _db
        .collection('documents')
        .doc(documentId)
        .collection('comments')
        .snapshots()
        .map((snapshot) {
          final items = snapshot.docs
              .map((doc) => DocumentComment.fromMap(doc.data()))
              .toList();
          items.sort((a, b) => a.createdAt.compareTo(b.createdAt));
          return items;
        });
  }

  static Future<void> deleteDocument(String documentId) async {
    final ref = _db.collection('documents').doc(documentId);
    final snapshots = await Future.wait([
      ref.collection('versions').get(),
      ref.collection('comments').get(),
    ]);
    final batch = _db.batch();
    for (final snapshot in snapshots) {
      for (final child in snapshot.docs) {
        batch.delete(child.reference);
      }
    }
    batch.delete(ref);
    await batch.commit();
  }

  static List<DocumentItem> getAllDocuments() {
    return List<DocumentItem>.from(_documentsCache)
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  static Stream<List<DocumentItem>> watchAllDocuments() async* {
    yield getAllDocuments();
    yield* _documentsChanges.stream.map((_) => getAllDocuments());
  }

  // ---------------- MEETINGS (schedule only, no live call integration) ----------------
  static Future<void> saveMeeting(MeetingItem meeting) async {
    await _db
        .collection('meetings')
        .doc(meeting.meetingId)
        .set(meeting.toMap());
  }

  static Future<void> deleteMeeting(String meetingId) async {
    await _db.collection('meetings').doc(meetingId).delete();
  }

  static List<MeetingItem> getAllMeetings() {
    return List<MeetingItem>.from(_meetingsCache)
      ..sort((a, b) => a.startTime.compareTo(b.startTime));
  }

  static Stream<List<MeetingItem>> watchAllMeetings() async* {
    yield getAllMeetings();
    yield* _meetingsChanges.stream.map((_) => getAllMeetings());
  }

  // ---------------- CONTACTS ----------------
  static Future<void> saveContact(ContactItem contact) async {
    await _db
        .collection('contacts')
        .doc(contact.contactId)
        .set(contact.toMap());
  }

  static Future<void> deleteContact(String contactId) async {
    await _db.collection('contacts').doc(contactId).delete();
  }

  static List<ContactItem> getAllContacts() {
    return List<ContactItem>.from(_contactsCache)
      ..sort((a, b) => a.name.compareTo(b.name));
  }

  static Stream<List<ContactItem>> watchAllContacts() async* {
    yield getAllContacts();
    yield* _contactsChanges.stream.map((_) => getAllContacts());
  }

  // ---------------- FAVORITES (per-user starred tasks) ----------------
  static Future<void> saveFavorite(FavoriteTask favorite) async {
    await _db
        .collection('favorites')
        .doc(favorite.favoriteId)
        .set(favorite.toMap());
  }

  static Future<void> removeFavorite(String favoriteId) async {
    await _db.collection('favorites').doc(favoriteId).delete();
  }

  /// Deterministic favoriteId so create/remove is idempotent per
  /// (userUid, taskId) pair without needing a query-then-delete round trip.
  static String favoriteIdFor(String userUid, String taskId) =>
      '${userUid}_$taskId';

  static bool isFavorite(String userUid, String taskId) {
    final id = favoriteIdFor(userUid, taskId);
    return _favoritesCache.any((f) => f.favoriteId == id);
  }

  static List<FavoriteTask> getFavoritesForUser(String userUid) {
    return _favoritesCache.where((f) => f.userUid == userUid).toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  static Stream<List<FavoriteTask>> watchFavoritesForUser(
    String userUid,
  ) async* {
    yield getFavoritesForUser(userUid);
    yield* _favoritesChanges.stream.map((_) => getFavoritesForUser(userUid));
  }

  // ---------------- POLLS ("تصويت") ----------------
  static Future<void> savePoll(AppPoll poll) async {
    await _db.collection('polls').doc(poll.pollId).set(poll.toMap());
  }

  /// Manager edit of an ACTIVE (or draft) poll — title/description/
  /// deadline/eligible-employees/choices, per the editing requirement.
  /// [resetVotes], when true, ALSO deletes every existing vote document
  /// (used when the manager confirms "changing choices after votes exist
  /// requires an explicit reset") — done as a best-effort batch delete
  /// rather than inside the same call as the poll field update, since
  /// Firestore has no cross-collection atomic "update doc + wipe
  /// subcollection" primitive; the poll update itself remains a single
  /// atomic write regardless.
  static Future<void> updatePoll(
    String pollId,
    Map<String, dynamic> fields, {
    bool resetVotes = false,
  }) async {
    if (resetVotes) {
      await _deleteAllVotes(pollId);
    }
    await _db.collection('polls').doc(pollId).update(fields);
  }

  static Future<void> _deleteAllVotes(String pollId) async {
    final snap = await _pollVotesRef(pollId).get();
    final batch = _db.batch();
    for (final doc in snap.docs) {
      batch.delete(doc.reference);
    }
    if (snap.docs.isNotEmpty) await batch.commit();
  }

  static Future<void> cancelPoll(String pollId, String managerUid) async {
    await _db.collection('polls').doc(pollId).update({
      'status': PollStatus.cancelled.name,
      'cancelledBy': managerUid,
      'cancelledAt': DateTime.now().toIso8601String(),
    });
  }

  static Future<void> deletePoll(String pollId) async {
    await _db.collection('polls').doc(pollId).delete();
  }

  static AppPoll? getPoll(String pollId) {
    for (final p in _pollsCache) {
      if (p.pollId == pollId) return p;
    }
    return null;
  }

  static List<AppPoll> getAllPolls() => List.unmodifiable(_pollsCache);

  /// Polls where [employeeUid] is a selected participant — used by the
  /// employee-side "تصويت" tab. Simple `.contains()` filter over the
  /// already-live cache (no composite Firestore index needed — mirrors
  /// `getCriteriaForEmployee`'s list-membership pattern). Draft polls are
  /// EXCLUDED here — an employee must never see a poll the manager has
  /// not yet published (see PollStatus.draft doc comment).
  static List<AppPoll> getPollsForEmployee(String employeeUid) {
    return _pollsCache
        .where(
          (p) =>
              p.participantUids.contains(employeeUid) &&
              p.status != PollStatus.draft,
        )
        .toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  static Stream<List<AppPoll>> watchAllPolls() async* {
    yield getAllPolls();
    yield* _pollsChanges.stream.map((_) => getAllPolls());
  }

  static Stream<List<AppPoll>> watchPollsForEmployee(
    String employeeUid,
  ) async* {
    yield getPollsForEmployee(employeeUid);
    yield* _pollsChanges.stream.map((_) => getPollsForEmployee(employeeUid));
  }

  // ---------------- POLL VOTES (subcollection `polls/{pollId}/votes`,
  //      deliberately NOT globally cached — see poll_model.dart doc
  //      comment on why full-vote visibility must be scoped per-poll and
  //      per-role rather than a single flat client-side cache every
  //      signed-in user could read from) ----------------
  static CollectionReference<Map<String, dynamic>> _pollVotesRef(
    String pollId,
  ) {
    return _db.collection('polls').doc(pollId).collection('votes');
  }

  /// Casts OR changes [employeeUid]'s vote on [pollId] — a plain `.set()`
  /// upsert keyed by the deterministic employeeUid document ID, so
  /// "change my vote" never needs a query-then-update round trip (mirrors
  /// `favoriteIdFor`'s deterministic-ID rationale). Deadline/status
  /// enforcement (no voting after close) is done by the CALLER
  /// (PollProvider.castVote) checking the live poll before calling this,
  /// AND independently by the Firestore security rule (see firestore.rules
  /// `polls/{pollId}/votes/{uid}` create/update rule, which re-checks
  /// `resource.data.deadline`/`status` server-side so a stale client can
  /// never bypass the deadline by racing a local check).
  static Future<void> castOrChangeVote(String pollId, PollVote vote) async {
    await _pollVotesRef(pollId).doc(vote.employeeUid).set(vote.toMap());
  }

  /// One-time read of every vote on [pollId] — used ONLY by the manager's
  /// live poll-detail view and by the auto-close result computation, both
  /// of which need the FULL set of votes at a point in time rather than a
  /// live per-vote stream. A `.snapshots()` stream variant
  /// ([watchVotesForPoll]) is provided separately for the manager's
  /// "live while open" detail screen.
  static Future<List<PollVote>> getVotesForPoll(String pollId) async {
    final snap = await _pollVotesRef(pollId).get();
    return snap.docs.map((d) => PollVote.fromMap(d.data())).toList();
  }

  /// Live stream of every vote on [pollId] — manager-only in practice
  /// (see firestore.rules: only the poll's `createdBy` manager may list
  /// this subcollection in full; an employee's read is restricted to
  /// their OWN vote document only, via [watchMyVote] below).
  static Stream<List<PollVote>> watchVotesForPoll(String pollId) {
    return _pollVotesRef(pollId).snapshots().map(
      (snap) => snap.docs.map((d) => PollVote.fromMap(d.data())).toList(),
    );
  }

  /// A single employee's own vote on [pollId] — this is the ONLY vote
  /// read path available to a participating employee (enforced by the
  /// security rule restricting `get`/`list` on this subcollection to
  /// `request.auth.uid == voteDocId` for non-managers), which is precisely
  /// what makes "the employee never sees anyone else's vote" hold even
  /// though the app has no separate backend server.
  static Stream<PollVote?> watchMyVote(String pollId, String employeeUid) {
    return _pollVotesRef(pollId)
        .doc(employeeUid)
        .snapshots()
        .map((snap) => snap.exists ? PollVote.fromMap(snap.data()!) : null);
  }

  /// Atomically ends [pollId] and creates its permanent [PollReport] in a
  /// SINGLE Firestore transaction — this is the exactly-once guarantee
  /// behind the whole auto-close/report pipeline (see poll_model.dart's
  /// AUTO-CLOSE ARCHITECTURE note): the transaction reads
  /// `polls/{pollId}.reportGenerated` first; if it is already `true`
  /// (another client won the race), the transaction is a no-op and
  /// returns `false`. Otherwise it writes BOTH the poll's ending fields
  /// (`status: ended`, `reportGenerated: true`, aggregate result fields)
  /// AND the `poll_reports/{pollId}` document in the same atomic
  /// operation, then returns `true` so the CALLER (PollProvider) knows it
  /// is the one that should also send the manager's "انتهى التصويت"
  /// notification (a notification write cannot itself be inside this
  /// Firestore transaction as a hard requirement, but gating it on this
  /// transaction's `true` return value means it is still sent exactly
  /// once — a client that loses the race gets `false` and sends nothing).
  static Future<bool> endPollAndGenerateReport({
    required AppPoll poll,
    required PollReport report,
  }) async {
    final pollRef = _db.collection('polls').doc(poll.pollId);
    final reportRef = _db.collection('poll_reports').doc(poll.pollId);
    return _db.runTransaction<bool>((tx) async {
      final freshSnap = await tx.get(pollRef);
      final alreadyGenerated =
          (freshSnap.data()?['reportGenerated'] as bool?) ?? false;
      if (alreadyGenerated) return false;

      tx.update(pollRef, {
        'status': PollStatus.ended.name,
        'reportGenerated': true,
        'endedAt': DateTime.now().toIso8601String(),
        'choiceCounts': report.choiceCounts,
        'winningChoiceIndex': report.winningChoiceIndex,
        'isTie': report.isTie,
        'tiedChoiceIndexes': report.tiedChoiceIndexes,
      });
      tx.set(reportRef, report.toMap());
      return true;
    });
  }

  static Future<PollReport?> getPollReport(String pollId) async {
    final snap = await _db.collection('poll_reports').doc(pollId).get();
    if (!snap.exists) return null;
    return PollReport.fromMap(snap.data()!);
  }

  static Stream<PollReport?> watchPollReport(String pollId) {
    return _db
        .collection('poll_reports')
        .doc(pollId)
        .snapshots()
        .map((snap) => snap.exists ? PollReport.fromMap(snap.data()!) : null);
  }

  /// Applies the manager's manual decision on a tied poll — the ONLY
  /// write allowed to change the winning choice on an ALREADY-ended poll
  /// (per requirement #3's tie-handling clause, carried over from the
  /// original binary design). `status` remains `ended` throughout; only
  /// the poll's `winningChoiceIndex`/`isTie`/`managerDecisionBy`/
  /// `managerDecisionAt` change, and the permanent [PollReport] document
  /// is separately updated to keep both records consistent (the report is
  /// the "permanent for every ended topic" artifact per requirement #6,
  /// so it must reflect the final, manager-resolved winner too).
  static Future<void> applyManagerTieDecision({
    required String pollId,
    required int decisionChoiceIndex,
    required String managerUid,
  }) async {
    await _db.collection('polls').doc(pollId).update({
      'winningChoiceIndex': decisionChoiceIndex,
      'isTie': false,
      'managerDecisionBy': managerUid,
      'managerDecisionAt': DateTime.now().toIso8601String(),
    });
    await _db.collection('poll_reports').doc(pollId).update({
      'winningChoiceIndex': decisionChoiceIndex,
      'isTie': false,
    });
  }

  /// "حث الموظفين على التصويت" — persists the cooldown timestamp on the
  /// poll document; the actual per-employee reminder notifications are
  /// written by the caller (PollProvider.remindNotYetVoted) via
  /// [saveNotification], one per not-yet-voted eligible employee.
  static Future<void> recordReminderSent(String pollId) async {
    await _db.collection('polls').doc(pollId).update({
      'lastReminderSentAt': DateTime.now().toIso8601String(),
    });
  }

  static Future<void> updatePollAdminNotes(String pollId, String notes) async {
    await _db.collection('polls').doc(pollId).update({'adminNotes': notes});
  }

  // ---------------- NOTIFICATIONS (NEW system — see notification_model.dart
  //      doc comment for why this did not previously exist in this
  //      codebase and is being introduced specifically for the Poll
  //      feature's §3 requirement) ----------------
  static Future<void> saveNotification(AppNotification notif) async {
    await _db
        .collection('notifications')
        .doc(notif.notificationId)
        .set(notif.toMap());
  }

  static List<AppNotification> getNotificationsForUser(String uid) {
    return _notificationsCache.where((n) => n.recipientUid == uid).toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  static int getUnreadNotificationCountForUser(String uid) {
    return _notificationsCache
        .where((n) => n.recipientUid == uid && n.readAt == null)
        .length;
  }

  static Stream<List<AppNotification>> watchNotificationsForUser(
    String uid,
  ) async* {
    yield getNotificationsForUser(uid);
    yield* _notificationsChanges.stream.map(
      (_) => getNotificationsForUser(uid),
    );
  }

  static Stream<int> watchUnreadNotificationCountForUser(String uid) async* {
    yield getUnreadNotificationCountForUser(uid);
    yield* _notificationsChanges.stream.map(
      (_) => getUnreadNotificationCountForUser(uid),
    );
  }

  static Future<void> markNotificationRead(String notificationId) async {
    await _db.collection('notifications').doc(notificationId).update({
      'readAt': DateTime.now().toIso8601String(),
    });
  }

  // ---------------- MANAGER DAILY/WEEKLY DIGEST ("ملخص المدير") — NEW.
  //      Deliberately NOT added to the global-cache pattern used by every
  //      other collection in this service (users/tasks/goals/etc.) — a
  //      digest is read exactly once per dashboard-open (existence check +
  //      today's doc fetch), not via a live list UI, so a dedicated
  //      one-shot get + a single doc stream (for the card itself) are
  //      simpler and avoid an unbounded global listener for a collection
  //      that will accumulate one document per manager per day forever. ----

  /// Direct, one-shot existence+fetch of today's digest for [managerUid] —
  /// used by DigestProvider's lazy "already generated?" check. Returns
  /// null if no digest exists yet for [dateKey].
  static Future<ManagerDigest?> getDigest(
    String managerUid,
    String dateKey,
  ) async {
    final id = '${managerUid}_$dateKey';
    final snap = await _db.collection('manager_digests').doc(id).get();
    if (!snap.exists) return null;
    return ManagerDigest.fromMap(snap.data()!);
  }

  /// Persists a freshly-computed digest. Per the model's doc comment, this
  /// document is never updated afterward — deterministic ID
  /// (`managerUid_dateKey`) means a second call for the same day simply
  /// overwrites, but DigestProvider's lazy check prevents that from ever
  /// happening in normal operation.
  static Future<void> saveDigest(ManagerDigest digest) async {
    await _db.collection('manager_digests').doc(digest.id).set(digest.toMap());
  }

  /// Live stream of today's digest document (used by the dashboard card so
  /// it appears the instant DigestProvider finishes generating/saving it,
  /// without requiring a manual refresh).
  static Stream<ManagerDigest?> watchDigest(String managerUid, String dateKey) {
    final id = '${managerUid}_$dateKey';
    return _db.collection('manager_digests').doc(id).snapshots().map((snap) {
      if (!snap.exists) return null;
      return ManagerDigest.fromMap(snap.data()!);
    });
  }

  /// Historical digests for [managerUid], newest first — feeds a future
  /// "تصفح الملخصات السابقة" browsing screen (per the explicit persistence
  /// requirement). Capped at 60 (~2 months of daily digests) to bound the
  /// read size.
  static Future<List<ManagerDigest>> getDigestHistory(String managerUid) async {
    final snap = await _db
        .collection('manager_digests')
        .where('managerUid', isEqualTo: managerUid)
        .get();
    final digests = snap.docs
        .map((d) => ManagerDigest.fromMap(d.data()))
        .toList();
    // Sorted in memory (NOT via .orderBy()) — deliberately avoids requiring
    // a composite Firestore index, per this project's established
    // "simple where() + sort in memory" query pattern (see doc comment on
    // Firestore query best practices elsewhere in this codebase).
    digests.sort((a, b) => b.dateKey.compareTo(a.dateKey));
    return digests.take(60).toList();
  }
}
