"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const {after, before, beforeEach, test} = require("node:test");
const {
  assertFails,
  assertSucceeds,
  initializeTestEnvironment,
} = require("@firebase/rules-unit-testing");
const {
  collection,
  deleteField,
  doc,
  getDoc,
  getDocs,
  query,
  runTransaction,
  serverTimestamp,
  setDoc,
  Timestamp,
  updateDoc,
  where,
  writeBatch,
} = require("firebase/firestore");

const projectId = "neotask-spark-rules-test";
const validProof = "a".repeat(64);
let testEnv;

async function provisionProof() {
  await testEnv.withSecurityRulesDisabled(async (context) => {
    await setDoc(doc(context.firestore(), "system", "manager_bootstrap"), {
      proofHash: validProof,
      createdAt: new Date().toISOString(),
    });
  });
}

function bootstrapTransaction(database, uid, proof) {
  const userRef = doc(database, "users", uid);
  const lockRef = doc(database, "system", "manager_lock");
  const proofRef = doc(database, "system", "manager_bootstrap");
  return runTransaction(database, async (transaction) => {
    const lock = await transaction.get(lockRef);
    assert.equal(lock.exists(), false);
    transaction.set(userRef, {
      uid,
      name: "Official Manager",
      email: "manager@neotask.local",
      employeeNumber: "900001",
      role: "manager",
      accountStatus: "active",
      createdAt: new Date().toISOString(),
      soundMessagesEnabled: true,
      soundTasksEnabled: true,
      remindersEnabled: true,
      weeklyCapacityHours: 40,
      managerWelcomeVersion: 0,
      bootstrapProof: proof,
    });
    transaction.set(doc(database, "user_directory", uid), {
      uid, name: "Official Manager", employeeNumber: "900001",
      role: "manager", accountStatus: "active", remindersEnabled: true,
    });
    transaction.set(lockRef, {
      createdBy: uid,
      createdAt: new Date().toISOString(),
    });
    transaction.delete(proofRef);
  });
}

before(async () => {
  testEnv = await initializeTestEnvironment({
    projectId,
    firestore: {
      rules: fs.readFileSync(
          path.join(__dirname, "..", "..", "firestore.rules"),
          "utf8",
      ),
    },
  });
});

beforeEach(async () => {
  await testEnv.clearFirestore();
  await provisionProof();
});

after(async () => {
  await testEnv.cleanup();
});

test("bootstrap proof cannot be read by an authenticated client", async () => {
  const database = testEnv.authenticatedContext("reader").firestore();
  await assertFails(getDoc(doc(database, "system", "manager_bootstrap")));
});

test("wrong proof cannot create a manager or lock", async () => {
  const database = testEnv.authenticatedContext("attacker").firestore();
  await assertFails(bootstrapTransaction(database, "attacker", "b".repeat(64)));
});

test("valid proof atomically creates one manager and consumes itself", async () => {
  const uid = "official-manager";
  const database = testEnv.authenticatedContext(uid).firestore();
  await assertSucceeds(bootstrapTransaction(database, uid, validProof));

  await testEnv.withSecurityRulesDisabled(async (context) => {
    const adminDb = context.firestore();
    assert.equal((await getDoc(doc(adminDb, "users", uid))).exists(), true);
    assert.equal(
        (await getDoc(doc(adminDb, "system", "manager_lock"))).exists(),
        true,
    );
    assert.equal(
        (await getDoc(doc(adminDb, "system", "manager_bootstrap"))).exists(),
        false,
    );
  });

  await assertSucceeds(
      updateDoc(doc(database, "users", uid), {
        bootstrapProof: deleteField(),
      }),
  );
});

test("an employee cannot promote their own profile", async () => {
  const uid = "employee";
  await testEnv.withSecurityRulesDisabled(async (context) => {
    await setDoc(doc(context.firestore(), "users", uid), {
      uid,
      employeeNumber: "400200",
      role: "employee",
      accountStatus: "active",
    });
  });
  const database = testEnv.authenticatedContext(uid).firestore();
  await assertFails(
      updateDoc(doc(database, "users", uid), {role: "manager"}),
  );
});

test("manager atomically links and removes an active agent rule record", async () => {
  const uid = "manager-agent-rules";
  await testEnv.withSecurityRulesDisabled(async (context) => {
    await setDoc(doc(context.firestore(), "users", uid), {
      uid,
      employeeNumber: "900010",
      role: "manager",
      accountStatus: "active",
    });
  });

  const database = testEnv.authenticatedContext(uid).firestore();
  const ruleId = "rule-1";
  const ideaId = "idea-1";
  const createBatch = writeBatch(database);
  createBatch.set(doc(database, "manager_agent_rules", ruleId), {
    ruleId,
    instruction: "نبّه الفريق عند تأخر المهمة",
    createdBy: uid,
    createdByName: "المدير",
    createdAt: serverTimestamp(),
    active: true,
  });
  createBatch.set(doc(database, "manager_ideas", ideaId), {
    ideaId,
    content: "نبّه الفريق عند تأخر المهمة",
    authorUid: uid,
    authorName: "المدير",
    createdAt: serverTimestamp(),
    status: "new",
    recordType: "rule",
    actionType: "update_agent_rule",
    recordTitle: "تنبيه المهام المتأخرة",
    ruleId,
  });

  await assertSucceeds(createBatch.commit());
  await assertSucceeds(
      getDoc(doc(database, "manager_agent_rules", ruleId)),
  );
  await assertSucceeds(getDoc(doc(database, "manager_ideas", ideaId)));

  const deleteBatch = writeBatch(database);
  deleteBatch.delete(doc(database, "manager_agent_rules", ruleId));
  deleteBatch.delete(doc(database, "manager_ideas", ideaId));
  await assertSucceeds(deleteBatch.commit());
});

async function seedPrivacyFixtures() {
  await testEnv.withSecurityRulesDisabled(async (context) => {
    const db = context.firestore();
    for (const [uid, role, accountStatus, employeeNumber] of [
      ['manager', 'manager', 'active', '900001'],
      ['owner', 'manager', 'active', '400161'],
      ['impostor', 'employee', 'active', '400161'],
      ['observer', 'designer', 'active', '400200'],
      ['alice', 'employee', 'active', '100001'],
      ['bob', 'employee', 'active', '100002'],
      ['pending', 'employee', 'pendingApproval', '100003'],
      ['deleted', 'employee', 'deleted', '100004'],
    ]) {
      await setDoc(doc(db, 'users', uid), {uid, name:uid, role, accountStatus, employeeNumber, remindersEnabled:true, email:`${uid}@example.test`});
      if (accountStatus === 'active' && role !== 'designer') {
        await setDoc(doc(db, 'user_directory', uid), {uid, name:uid, role, accountStatus, employeeNumber, remindersEnabled:true});
      }
    }
    await setDoc(doc(db, 'tasks', 'alice-task'), {assignedTo:'alice', assignedBy:'manager'});
    await setDoc(doc(db, 'tasks', 'pending-transfer'), {
      assignedTo:'alice', assignedBy:'manager', reassignRequestedTo:'bob', reassignRequestedStatus:'pending',
    });
    await setDoc(doc(db, 'tasks', 'approved-transfer'), {
      assignedTo:'alice', assignedBy:'manager', reassignRequestedTo:'bob', reassignRequestedStatus:'awaitingNewEmployee',
    });
    await setDoc(doc(db, 'task_history', 'alice-history'), {taskId:'alice-task', actorUid:'alice'});
    await setDoc(doc(db, 'messages', 'alice-message'), {senderUid:'alice', recipientUid:'manager'});
    await setDoc(doc(db, 'notifications', 'alice-notice'), {recipientUid:'alice'});
    await setDoc(doc(db, 'calendar_imports', 'alice-event'), {userUid:'alice'});
    await setDoc(doc(db, 'calendar_settings', 'alice'), {icsUrl:'https://example.test/calendar'});
    await setDoc(doc(db, 'favorites', 'alice-favorite'), {userUid:'alice'});
    await setDoc(doc(db, 'contacts', 'alice-contact'), {createdBy:'alice'});
    await setDoc(doc(db, 'meetings', 'alice-meeting'), {createdBy:'alice', participantUids:['alice']});
    await setDoc(doc(db, 'polls', 'alice-poll'), {createdBy:'manager', participantUids:['alice']});
    await setDoc(doc(db, 'poll_reports', 'alice-poll'), {pollId:'alice-poll', responses:['private']});
  });
}

test('private employee records require ownership or participation', async () => {
  await seedPrivacyFixtures();
  const alice = testEnv.authenticatedContext('alice').firestore();
  const bob = testEnv.authenticatedContext('bob').firestore();
  const manager = testEnv.authenticatedContext('manager').firestore();
  const owner = testEnv.authenticatedContext('owner').firestore();
  const observer = testEnv.authenticatedContext('observer').firestore();
  const pending = testEnv.authenticatedContext('pending').firestore();
  const deleted = testEnv.authenticatedContext('deleted').firestore();
  const paths = [
    ['tasks','alice-task'], ['task_history','alice-history'], ['messages','alice-message'],
    ['notifications','alice-notice'], ['calendar_imports','alice-event'],
    ['calendar_settings','alice'], ['favorites','alice-favorite'], ['contacts','alice-contact'],
    ['meetings','alice-meeting'], ['polls','alice-poll'],
  ];
  for (const path of paths) {
    await assertSucceeds(getDoc(doc(alice, ...path)));
    await assertFails(getDoc(doc(bob, ...path)));
    await assertSucceeds(getDoc(doc(manager, ...path)));
    await assertSucceeds(getDoc(doc(owner, ...path)));
    await assertSucceeds(getDoc(doc(observer, ...path)));
    await assertFails(getDoc(doc(pending, ...path)));
    await assertFails(getDoc(doc(deleted, ...path)));
  }
  await assertSucceeds(getDoc(doc(pending,'users','pending')));
  await assertFails(getDocs(collection(pending,'users')));
  await assertSucceeds(getDoc(doc(bob,'tasks','approved-transfer')));
  await assertFails(getDoc(doc(bob,'tasks','pending-transfer')));
  await assertFails(getDoc(doc(alice,'poll_reports','alice-poll')));
  await assertSucceeds(getDoc(doc(manager,'poll_reports','alice-poll')));
  await assertFails(getDoc(doc(testEnv.authenticatedContext('impostor').firestore(),'tasks','alice-task')));
});

test('full profiles stay private while active colleagues see a minimal directory', async () => {
  await seedPrivacyFixtures();
  const alice = testEnv.authenticatedContext('alice').firestore();
  const manager = testEnv.authenticatedContext('manager').firestore();
  const pending = testEnv.authenticatedContext('pending').firestore();
  await assertSucceeds(getDoc(doc(alice,'users','alice')));
  await assertFails(getDoc(doc(alice,'users','bob')));
  await assertFails(getDocs(collection(alice,'users')));
  await assertSucceeds(getDoc(doc(manager,'users','bob')));
  const directory = await assertSucceeds(getDocs(collection(alice,'user_directory')));
  assert.equal(directory.docs.some((item) => item.id === 'observer'), false);
  assert.equal(directory.docs.some((item) => item.id === 'owner'), true);
  assert.equal(directory.docs.some((item) => 'email' in item.data()), false);
  await assertFails(getDocs(collection(pending,'user_directory')));
});

test('directory entries match profiles and update atomically with approvals and preferences', async () => {
  await seedPrivacyFixtures();
  const manager = testEnv.authenticatedContext('manager').firestore();
  const alice = testEnv.authenticatedContext('alice').firestore();
  const approval = writeBatch(manager);
  approval.update(doc(manager,'users','pending'),{accountStatus:'active'});
  approval.set(doc(manager,'user_directory','pending'), {
    uid:'pending', name:'pending', employeeNumber:'100003', role:'employee', accountStatus:'active', remindersEnabled:true,
  });
  await assertSucceeds(approval.commit());
  const preference = writeBatch(alice);
  preference.update(doc(alice,'users','alice'),{remindersEnabled:false});
  preference.update(doc(alice,'user_directory','alice'),{remindersEnabled:false});
  await assertSucceeds(preference.commit());
  await assertFails(updateDoc(doc(alice,'user_directory','alice'),{role:'manager'}));
  await assertFails(updateDoc(doc(alice,'user_directory','alice'),{email:'private'}));
  await assertFails(updateDoc(doc(alice,'user_directory','bob'),{name:'impostor'}));
});

test('poll reports require the actual ending transaction', async () => {
  await seedPrivacyFixtures();
  await testEnv.withSecurityRulesDisabled(async (context) => {
    await setDoc(doc(context.firestore(),'polls','expired'), {
      createdBy:'manager', participantUids:['alice'], status:'active',
      reportGenerated:false, deadline:Timestamp.fromDate(new Date('2020-01-01T00:00:00Z')),
    });
  });
  const alice = testEnv.authenticatedContext('alice').firestore();
  const bob = testEnv.authenticatedContext('bob').firestore();
  await assertFails(setDoc(doc(bob,'poll_reports','expired'),{pollId:'expired'}));
  await assertFails(setDoc(doc(alice,'poll_reports','expired'),{pollId:'expired'}));
  const ending = writeBatch(alice);
  ending.update(doc(alice,'polls','expired'),{status:'ended',reportGenerated:true});
  ending.set(doc(alice,'poll_reports','expired'),{pollId:'expired'});
  await assertSucceeds(ending.commit());
});

test('employee queries match the rules while unfiltered queries are rejected', async () => {
  await seedPrivacyFixtures();
  const alice = testEnv.authenticatedContext('alice').firestore();
  const bob = testEnv.authenticatedContext('bob').firestore();
  const manager = testEnv.authenticatedContext('manager').firestore();
  for (const name of ['tasks','messages','notifications','calendar_imports','contacts','favorites','meetings','polls']) {
    await assertFails(getDocs(collection(alice,name)));
    await assertSucceeds(getDocs(collection(manager,name)));
  }
  await assertSucceeds(getDocs(query(collection(alice,'tasks'),where('assignedTo','==','alice'))));
  await assertSucceeds(getDocs(query(collection(bob,'tasks'),where('reassignRequestedTo','==','bob'),where('reassignRequestedStatus','==','awaitingNewEmployee'))));
  await assertSucceeds(getDocs(query(collection(alice,'task_history'),where('taskId','==','alice-task'))));
  await assertFails(getDocs(query(collection(bob,'task_history'),where('taskId','==','alice-task'))));
  await assertSucceeds(getDocs(query(collection(alice,'messages'),where('senderUid','==','alice'))));
  await assertSucceeds(getDocs(query(collection(alice,'messages'),where('recipientUid','==','alice'))));
  await assertSucceeds(getDocs(query(collection(alice,'notifications'),where('recipientUid','==','alice'))));
  await assertSucceeds(getDocs(query(collection(alice,'calendar_imports'),where('userUid','==','alice'))));
  await assertSucceeds(getDocs(query(collection(alice,'favorites'),where('userUid','==','alice'))));
  await assertSucceeds(getDocs(query(collection(alice,'contacts'),where('createdBy','==','alice'))));
  await assertSucceeds(getDocs(query(collection(alice,'meetings'),where('participantUids','array-contains','alice'))));
  await assertSucceeds(getDocs(query(collection(alice,'meetings'),where('createdBy','==','alice'))));
  await assertSucceeds(getDocs(query(collection(alice,'polls'),where('participantUids','array-contains','alice'))));
});

test('calendar writes cannot replace or delete another user\'s private feed', async () => {
  await seedPrivacyFixtures();
  const alice = testEnv.authenticatedContext('alice').firestore();
  const bob = testEnv.authenticatedContext('bob').firestore();
  await assertSucceeds(setDoc(doc(alice,'calendar_settings','alice'),{icsUrl:'https://example.test/new'}));
  await assertFails(setDoc(doc(bob,'calendar_settings','alice'),{icsUrl:'https://example.test/takeover'}));
  await assertFails(updateDoc(doc(bob,'calendar_imports','alice-event'),{userUid:'bob'}));
});

test('invites cannot be listed and registration must consume a real token atomically', async () => {
  await seedPrivacyFixtures();
  const manager = testEnv.authenticatedContext('manager').firestore();
  const newUser = testEnv.authenticatedContext('new-user').firestore();
  const visitor = testEnv.unauthenticatedContext().firestore();
  const token = '12345678-1234-4abc-8abc-123456789abc';
  const inviteRef = doc(manager,'invitations',token);
  await assertSucceeds(setDoc(inviteRef,{token,createdBy:'manager',status:'pending'}));
  await assertSucceeds(getDoc(doc(visitor,'invitations',token)));
  await assertFails(getDocs(collection(visitor,'invitations')));
  await assertFails(getDocs(collection(newUser,'invitations')));
  await assertSucceeds(getDocs(collection(manager,'invitations')));
  const profile = {uid:'new-user',role:'employee',accountStatus:'pendingApproval',invitationToken:token};
  await assertFails(setDoc(doc(newUser,'users','new-user'),profile));
  const batch = writeBatch(newUser);
  batch.set(doc(newUser,'users','new-user'),profile);
  batch.update(doc(newUser,'invitations',token),{status:'used',usedByUid:'new-user',usedAt:'now'});
  await assertSucceeds(batch.commit());
  await assertFails(getDoc(doc(visitor,'invitations',token)));
  await assertSucceeds(updateDoc(doc(newUser,'users','new-user'),{invitationToken:deleteField()}));
});
