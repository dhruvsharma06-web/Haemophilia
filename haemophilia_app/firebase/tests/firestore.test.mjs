import { readFileSync } from 'node:fs';
import { before, after, beforeEach, test } from 'node:test';
import assert from 'node:assert/strict';
import { initializeTestEnvironment, assertSucceeds, assertFails } from '@firebase/rules-unit-testing';
import { doc, collection, setDoc, getDoc, getDocs, query, where, updateDoc, writeBatch, serverTimestamp, Timestamp, documentId } from 'firebase/firestore';

let env;
const version='2026-10-02-v1';
const future=Timestamp.fromMillis(Date.now()+3600000);
const past=Timestamp.fromMillis(Date.now()-3600000);
const recent=Timestamp.fromMillis(Date.now()-900000);
const profile=(role,doctorId=null)=>({role, doctorId, email:`${role}@example.com`, accountActive:true, isApproved:role==='doctor', consentVersion:version, onboardingCompleted:true});
const db=(uid)=>env.authenticatedContext(uid,{email:`${uid}@example.com`}).firestore();
before(async()=>{env=await initializeTestEnvironment({projectId:'demo-hemo-workflow',firestore:{host:'127.0.0.1',port:8089,rules:readFileSync(process.env.HEMO_RULES_PATH || new URL('../firestore.rules',import.meta.url),'utf8')}});});
after(async()=>{await env.cleanup();});
beforeEach(async()=>{
 await env.clearFirestore();
 await env.withSecurityRulesDisabled(async(context)=>{
  const store=context.firestore(); const batch=writeBatch(store);
  for(const [id,data] of Object.entries({admin:profile('admin'),doctor:profile('doctor'),otherDoctor:profile('doctor'),pending:profile('pending_doctor'),patient:profile('patient','doctor'),otherPatient:profile('patient','otherDoctor'),inactive:{...profile('doctor'),accountActive:false},legacy:{role:'doctor',accountActive:true}}))batch.set(doc(store,'users',id),data);
  batch.set(doc(store,'exerciseAssignments','patient'),{patientId:'patient',doctorId:'doctor',sessionId:'patient_existing',assignmentId:'original',status:'assigned',scheduledAt:recent,expiresAt:future,exercises:[{exercise:'assisted_shoulder_flexion'}]});
  batch.set(doc(store,'assessmentSessions','patient_existing'),{sessionId:'patient_existing',patientId:'patient',doctorId:'doctor',status:'paused',practice:false,startedAt:past,totalReps:4,totalCorrectReps:3});
  batch.set(doc(store,'conversations','patient_doctor'),{patientId:'patient',doctorId:'doctor'});
  batch.set(doc(store,'conversations','patient_doctor','messages','existing'),{conversationId:'patient_doctor',patientId:'patient',doctorId:'doctor',senderId:'patient',text:'hello'});
  await batch.commit();
 });
});

test('new patient can create own consented profile; cannot create doctor/admin',async()=>{
 const store=db('newuser');const data={...profile('patient'),email:'newuser@example.com'};
 await assertSucceeds(setDoc(doc(store,'users','newuser'),data));
 await assertFails(updateDoc(doc(store,'users','newuser'),{role:'doctor',isApproved:true}));
 await assertFails(setDoc(doc(db('newadmin'),'users','newadmin'),{...data,email:'newadmin@example.com',role:'admin'}));
});
test('new pending doctor can register, mirror application; pending has no patient access',async()=>{
 const store=db('newdoctor');await assertSucceeds(setDoc(doc(store,'users','newdoctor'),{...profile('pending_doctor'),email:'newdoctor@example.com'}));
 await assertSucceeds(setDoc(doc(store,'doctorApplications','newdoctor'),{isApproved:false}));
 await assertFails(getDoc(doc(store,'users','patient')));
 await assertFails(getDoc(doc(db('pending'),'assessmentSessions','patient_existing')));
});
test('unapproved and inactive doctors cannot read records; existing approved legacy doctor remains supported',async()=>{
 await assertFails(getDoc(doc(db('inactive'),'users','patient')));
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'users','doctor'),{isApproved:false}));
 await assertFails(getDoc(doc(db('doctor'),'users','patient')));
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'users','patient'),{doctorId:'legacy'}));
 await assertSucceeds(getDoc(doc(db('legacy'),'users','patient')));
});
test('doctor patients query includes newly assigned patients with no exercise plan',async()=>{
 await assertSucceeds(getDocs(query(collection(db('doctor'),'users'),where('role','==','patient'),where('doctorId','==','doctor'))));
 await assertFails(getDocs(query(collection(db('doctor'),'users'),where('role','==','patient'))));
 await env.withSecurityRulesDisabled(c=>setDoc(doc(c.firestore(),'users','newAssignedPatient'),profile('patient','doctor')));
 await assertSucceeds(getDoc(doc(db('doctor'),'exerciseAssignments','newAssignedPatient')));
});
test('patient doctor picker only returns their current assigned doctor',async()=>{
 await assertSucceeds(getDocs(query(collection(db('patient'),'users'),where(documentId(),'==','doctor'))));
 await assertFails(getDocs(query(collection(db('patient'),'users'),where('role','==','doctor'))));
});
test('doctor can review assigned records; unrelated patient/doctor cannot',async()=>{
 await assertSucceeds(getDoc(doc(db('doctor'),'assessmentSessions','patient_existing')));
 await assertSucceeds(getDocs(query(collection(db('doctor'),'assessmentSessions'),where('patientId','==','patient'))));
 await assertFails(getDoc(doc(db('otherDoctor'),'assessmentSessions','patient_existing')));
 await assertFails(getDoc(doc(db('otherPatient'),'assessmentSessions','patient_existing')));
});
test('transfer immediately revokes previous doctor and exposes full history to new doctor',async()=>{
 await assertSucceeds(updateDoc(doc(db('admin'),'users','patient'),{doctorId:'otherDoctor'}));
 await assertFails(getDoc(doc(db('doctor'),'assessmentSessions','patient_existing')));
 await assertSucceeds(getDoc(doc(db('otherDoctor'),'assessmentSessions','patient_existing')));
 await assertFails(getDocs(collection(db('doctor'),'conversations','patient_doctor','messages')));
});
test('patient cannot change routing, role, approval or server report',async()=>{
 const store=db('patient');
 for(const change of [{doctorId:'otherDoctor'},{role:'admin'},{isApproved:true},{accountActive:false}]) await assertFails(updateDoc(doc(store,'users','patient'),change));
 await assertFails(updateDoc(doc(store,'assessmentSessions','patient_existing'),{report:{totalReps:999}}));
 await assertFails(updateDoc(doc(store,'assessmentSessions','patient_existing'),{doctorId:'otherDoctor'}));
});
test('patients can read their schedules but cannot activate future or unrelated occurrences',async()=>{
 const store=db('doctor');const data={patientId:'patient',doctorId:'doctor',seriesId:'series',sessionName:'Morning',exercises:[{exercise:'assisted_shoulder_flexion',targetCorrectReps:3}],exerciseProgress:[],scheduledAt:future,expiresAt:Timestamp.fromMillis(future.toMillis()+3600000),status:'scheduled',createdAt:serverTimestamp()};
 await assertSucceeds(setDoc(doc(store,'exerciseSchedules','valid'),data));
 await assertSucceeds(getDoc(doc(db('patient'),'exerciseSchedules','valid')));
 await assertFails(getDoc(doc(db('otherPatient'),'exerciseSchedules','valid')));
 await assertFails(updateDoc(doc(db('patient'),'exerciseSchedules','valid'),{status:'activated',updatedAt:serverTimestamp()}));
 await assertFails(setDoc(doc(db('otherDoctor'),'exerciseSchedules','wrong'),data));
 await assertFails(setDoc(doc(store,'exerciseSchedules','past'),{...data,scheduledAt:past}));
 await assertFails(updateDoc(doc(store,'exerciseSchedules','valid'),{status:'activated'}));
 await assertSucceeds(updateDoc(doc(store,'exerciseSchedules','valid'),{status:'cancelled',updatedAt:serverTimestamp()}));
});
test('camera session needs consent, no-bleeding affirmation and a due assignment',async()=>{
 const store=db('patient'); const payload={sessionId:'patient_new',patientId:'patient',doctorId:'doctor',status:'active',practice:false,safetyConfirmedAt:serverTimestamp(),recordingConsentVersion:version,startedAt:serverTimestamp()};
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{sessionId:''}));
 await assertSucceeds(getDoc(doc(store,'assessmentSessions','patient_new')));
 await assertFails(setDoc(doc(store,'assessmentSessions','patient_new'),{...payload,safetyConfirmedAt:null}));
 const start=writeBatch(store);
 start.set(doc(store,'assessmentSessions','patient_new'),payload);
 start.update(doc(store,'exerciseAssignments','patient'),{status:'in_progress',sessionId:'patient_new'});
 await assertSucceeds(start.commit());
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{scheduledAt:future}));
 await assertFails(setDoc(doc(store,'assessmentSessions','patient_future'),{...payload,sessionId:'patient_future'}));
 await assertFails(setDoc(doc(store,'assessmentSessions','patient_practice'),{...payload,sessionId:'patient_practice',practice:true}));
});
test('session pause/resume keeps totals under the same record; completed sessions cannot restart',async()=>{
 const store=db('patient'); const ref=doc(store,'assessmentSessions','patient_existing');
 await assertSucceeds(updateDoc(ref,{status:'active',resumedAt:serverTimestamp(),totalReps:4}));
 await assertSucceeds(updateDoc(ref,{status:'paused',totalReps:7,totalCorrectReps:5}));
 assert.equal((await getDoc(ref)).data().totalReps,7);
 await assertSucceeds(updateDoc(ref,{status:'completed',totalReps:9}));
 await assertFails(updateDoc(ref,{status:'active'}));
});
test('assignment and session pause batch commits together and preserves counts',async()=>{
 const store=db('patient');const batch=writeBatch(store);
 batch.update(doc(store,'exerciseAssignments','patient'),{status:'paused',sessionId:'patient_existing',totalCompletedReps:7});
 batch.update(doc(store,'assessmentSessions','patient_existing'),{status:'paused',totalReps:7,totalCorrectReps:5});
 await assertSucceeds(batch.commit());
 assert.equal((await getDoc(doc(store,'exerciseAssignments','patient'))).data().totalCompletedReps,7);
 assert.equal((await getDoc(doc(store,'assessmentSessions','patient_existing'))).data().totalReps,7);
});
test('patient cannot start or resume any future or expired session',async()=>{
 const ref=doc(db('patient'),'exerciseAssignments','patient');
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{scheduledAt:future}));
 await assertFails(updateDoc(ref,{status:'in_progress'}));
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{scheduledAt:past,expiresAt:past}));
 await assertFails(updateDoc(ref,{status:'in_progress'}));
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{status:'paused'}));
 await assertFails(updateDoc(ref,{status:'in_progress'}));
});
test('assigned pair can chat atomically; unrelated doctor cannot spoof or send',async()=>{
 const store=db('patient'); const batch=writeBatch(store);
 batch.set(doc(store,'conversations','patient_doctor','messages','new'),{conversationId:'patient_doctor',patientId:'patient',doctorId:'doctor',senderId:'patient',text:'question',createdAt:serverTimestamp()});
 batch.set(doc(store,'conversations','patient_doctor'),{patientId:'patient',doctorId:'doctor',lastMessage:'question'},{merge:true});
 await assertSucceeds(batch.commit());
 await assertFails(setDoc(doc(db('otherDoctor'),'conversations','patient_doctor','messages','spoof'),{conversationId:'patient_doctor',patientId:'patient',doctorId:'doctor',senderId:'otherDoctor',text:'bad'}));
});
test('support can create ticket and initial message together; only owner/admin can read/reply',async()=>{
 const store=db('patient');const batch=writeBatch(store);
 batch.set(doc(store,'supportTickets','help'),{userId:'patient',status:'open',category:'Doctor not responding',submittedByRole:'patient'});
 batch.set(doc(store,'supportTickets','help','messages','first'),{senderId:'patient',text:'Please help',createdAt:serverTimestamp()});
 await assertSucceeds(batch.commit());
 await assertSucceeds(getDocs(collection(store,'supportTickets','help','messages')));
 await assertFails(getDoc(doc(db('otherPatient'),'supportTickets','help')));
 await assertSucceeds(setDoc(doc(db('admin'),'supportTickets','help','messages','reply'),{senderId:'admin',text:'We will help'}));
 await assertFails(updateDoc(doc(store,'supportTickets','help'),{status:'closed'}));
 await assertSucceeds(updateDoc(doc(db('admin'),'supportTickets','help'),{status:'resolved',resolvedAt:serverTimestamp(),resolvedBy:'admin',updatedAt:serverTimestamp()}));
});
test('grievances: owner and admin resolve/reopen; spoofed role and resolver are refused',async()=>{
 const store=db('patient');
 await assertFails(setDoc(doc(store,'supportTickets','spoof'),{userId:'patient',status:'open',category:'Other',submittedByRole:'admin'}));
 await assertFails(setDoc(doc(store,'supportTickets','extra'),{userId:'patient',status:'open',category:'Other',submittedByRole:'patient',priority:'urgent'}));
 await assertSucceeds(setDoc(doc(store,'supportTickets','t1'),{userId:'patient',status:'open',category:'Other',submittedByRole:'patient',createdAt:serverTimestamp(),updatedAt:serverTimestamp()}));
 await assertFails(updateDoc(doc(store,'supportTickets','t1'),{status:'resolved',resolvedBy:'admin'}));
 await assertSucceeds(updateDoc(doc(store,'supportTickets','t1'),{status:'resolved',resolvedBy:'patient',resolvedAt:serverTimestamp(),updatedAt:serverTimestamp()}));
 await assertSucceeds(updateDoc(doc(store,'supportTickets','t1'),{status:'open',reopenedAt:serverTimestamp(),updatedAt:serverTimestamp()}));
 await assertFails(updateDoc(doc(db('otherPatient'),'supportTickets','t1'),{status:'resolved'}));
 await assertFails(updateDoc(doc(db('admin'),'supportTickets','t1'),{category:'Changed'}));
});
test('single active device: an older sign-in loses access once a newer one claims the session',async()=>{
 const now=Math.floor(Date.now()/1000);
 const at=(uid,authTime)=>env.authenticatedContext(uid,{email:`${uid}@example.com`,auth_time:authTime}).firestore();
 const oldDevice=at('patient',now-600), newDevice=at('patient',now);
 await assertSucceeds(getDoc(doc(oldDevice,'assessmentSessions','patient_existing')));
 // A device may only record its own sign-in time, and never move it backwards.
 await assertFails(updateDoc(doc(newDevice,'users','patient'),{sessionValidAfter:now+100}));
 await assertSucceeds(updateDoc(doc(newDevice,'users','patient'),{sessionValidAfter:now}));
 await assertFails(updateDoc(doc(oldDevice,'users','patient'),{sessionValidAfter:now-600}));
 // The displaced device can still read its own profile (to sign out) but nothing else.
 await assertSucceeds(getDoc(doc(oldDevice,'users','patient')));
 await assertFails(getDoc(doc(oldDevice,'assessmentSessions','patient_existing')));
 await assertFails(getDocs(collection(oldDevice,'users','patient','notifications')));
 await assertSucceeds(getDoc(doc(newDevice,'assessmentSessions','patient_existing')));
});
test('exercise tutorials: admin writes validated YouTube links; everyone signed in reads',async()=>{
 const good={videoId:'dQw4w9WgXcQ',url:'https://www.youtube.com/watch?v=dQw4w9WgXcQ',title:'Heel slide',updatedBy:'admin',updatedAt:serverTimestamp()};
 await assertSucceeds(setDoc(doc(db('admin'),'exerciseTutorials','heel_slide'),good));
 await assertFails(setDoc(doc(db('admin'),'exerciseTutorials','squat'),{...good,url:'https://evil.example/x'}));
 await assertFails(setDoc(doc(db('doctor'),'exerciseTutorials','squat'),{...good,updatedBy:'doctor'}));
 await assertSucceeds(getDoc(doc(db('patient'),'exerciseTutorials','heel_slide')));
});
test('calibration is set by the assigned doctor only; patients read it',async()=>{
 const data={mode:'manual',manualTarget:120,updatedBy:'doctor',updatedAt:serverTimestamp()};
 await assertSucceeds(setDoc(doc(db('doctor'),'users','patient','calibrations','assisted_shoulder_flexion'),data));
 await assertFails(setDoc(doc(db('otherDoctor'),'users','patient','calibrations','assisted_shoulder_flexion'),{...data,updatedBy:'otherDoctor'}));
 await assertFails(setDoc(doc(db('patient'),'users','patient','calibrations','assisted_shoulder_flexion'),{...data,updatedBy:'patient'}));
 await assertFails(setDoc(doc(db('doctor'),'users','patient','calibrations','heel_slide'),{mode:'manual',updatedBy:'doctor',updatedAt:serverTimestamp()}));
 await assertSucceeds(getDoc(doc(db('patient'),'users','patient','calibrations','assisted_shoulder_flexion')));
});
test('per-side calibration docs are writable by the assigned doctor only; patient reads them',async()=>{
 const base={updatedBy:'doctor',updatedAt:serverTimestamp()};
 for(const id of ['elbow_flexion_extension__left','heel_slide__right']){
  const ref=(uid)=>doc(db(uid),'users','patient','calibrations',id);
  await assertSucceeds(setDoc(ref('doctor'),{...base,mode:'manual',manualTarget:95}));
  await assertSucceeds(setDoc(ref('doctor'),{...base,mode:'adaptive'}));
  await assertFails(setDoc(ref('otherDoctor'),{...base,updatedBy:'otherDoctor',mode:'manual',manualTarget:95}));
  await assertFails(setDoc(ref('otherDoctor'),{...base,updatedBy:'otherDoctor',mode:'adaptive'}));
  await assertSucceeds(getDoc(ref('patient')));
 }
});
test('doctor can schedule exercises with a side; patient activation copies them unchanged',async()=>{
 const exercises=[{exercise:'heel_slide',name:'Heel Slide',targetCorrectReps:10,order:0,side:'left'},{exercise:'squat',name:'Squat',targetCorrectReps:5,order:1}];
 const data={patientId:'patient',doctorId:'doctor',seriesId:'series',sessionName:'Sided',exercises,exerciseProgress:[],scheduledAt:future,expiresAt:Timestamp.fromMillis(future.toMillis()+3600000),status:'scheduled',createdAt:serverTimestamp()};
 await assertSucceeds(setDoc(doc(db('doctor'),'exerciseSchedules','sided'),data));
 assert.deepEqual((await getDoc(doc(db('patient'),'exerciseSchedules','sided'))).data().exercises,exercises);
 const due={...data,scheduledAt:recent,expiresAt:future,status:'scheduled'};delete due.createdAt;delete due.seriesId;
 await env.withSecurityRulesDisabled(async(c)=>{
  await setDoc(doc(c.firestore(),'exerciseSchedules','sideddue'),due);
  await updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{status:'completed'});
 });
 const store=db('patient'); const batch=writeBatch(store);
 batch.set(doc(store,'exerciseAssignments','patient'),{...due,sourceScheduleId:'sideddue',scheduleId:'sideddue',status:'assigned',createdAt:serverTimestamp(),updatedAt:serverTimestamp()});
 batch.update(doc(store,'exerciseSchedules','sideddue'),{status:'activated',updatedAt:serverTimestamp()});
 batch.set(doc(store,'users','patient','notifications','schedule_sideddue'),{senderId:'patient',read:false,createdAt:serverTimestamp(),title:'Exercise session available',data:{type:'session_assigned',patientId:'patient',doctorId:'doctor',scheduleId:'sideddue'}});
 await assertSucceeds(batch.commit());
 assert.deepEqual((await getDoc(doc(store,'exerciseAssignments','patient'))).data().exercises,exercises);
});
test('exercise snapshots: patient stores at most two per day; assigned doctor reviews',async()=>{
 const data={patientId:'patient',doctorId:'doctor',exercise:'heel_slide',day:'2026-10-30',sessionId:'s',images:[{path:'p'}],trainingEligible:false,updatedAt:serverTimestamp()};
 await assertSucceeds(setDoc(doc(db('patient'),'users','patient','exerciseSnapshots','2026-10-30_heel_slide'),data));
 await assertFails(setDoc(doc(db('patient'),'users','patient','exerciseSnapshots','2026-10-30_squat'),data));
 await assertFails(setDoc(doc(db('patient'),'users','patient','exerciseSnapshots','2026-10-30_heel_slide'),{...data,images:[{},{},{}]}));
 await assertFails(setDoc(doc(db('patient'),'users','patient','exerciseSnapshots','2026-10-30_heel_slide'),{...data,trainingEligible:true}));
 await assertSucceeds(getDoc(doc(db('doctor'),'users','patient','exerciseSnapshots','2026-10-30_heel_slide')));
 await assertFails(getDoc(doc(db('otherDoctor'),'users','patient','exerciseSnapshots','2026-10-30_heel_slide')));
});
test('notifications can only reach assigned recipients and cannot fake successful delivery',async()=>{
 const data={senderId:'patient',title:'New message',body:'Open app',read:false,data:{type:'new_message'}};
 await assertSucceeds(setDoc(doc(db('patient'),'users','doctor','notifications','notice'),data));
 await assertFails(setDoc(doc(db('patient'),'users','otherDoctor','notifications','notice'),data));
 await assertFails(updateDoc(doc(db('doctor'),'users','doctor','notifications','notice'),{pushStatus:'sent'}));
 await assertSucceeds(updateDoc(doc(db('doctor'),'users','doctor','notifications','notice'),{read:true}));
});

test('legacy paused sessions can initialize missing resume metadata once',async()=>{
 const ref=doc(db('patient'),'assessmentSessions','patient_legacy');
 await env.withSecurityRulesDisabled(c=>setDoc(doc(c.firestore(),'assessmentSessions','patient_legacy'),{sessionId:'patient_legacy',patientId:'patient',doctorId:'doctor',status:'paused',totalReps:4}));
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{sessionId:'patient_legacy'}));
 await assertSucceeds(updateDoc(ref,{status:'active',startedAt:serverTimestamp(),practice:false,totalReps:4}));
 await assertFails(updateDoc(ref,{startedAt:past}));
 await assertFails(updateDoc(ref,{practice:true}));
 assert.equal((await getDoc(ref)).data().totalReps,4);
});

test('patient activates a due schedule atomically; cannot overwrite paused work or alter prescriptions',async()=>{
 const schedule={patientId:'patient',doctorId:'doctor',sessionName:'Due session',exercises:[{exercise:'assisted_shoulder_flexion',targetCorrectReps:3}],exerciseProgress:[],scheduledAt:recent,expiresAt:future,status:'scheduled'};
 await env.withSecurityRulesDisabled(async(c)=>{
  await setDoc(doc(c.firestore(),'exerciseSchedules','due'),schedule);
  await updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{status:'paused'});
 });
 function activate(extra={}) {
  const store=db('patient'); const batch=writeBatch(store);
  batch.set(doc(store,'exerciseAssignments','patient'),{...schedule,sourceScheduleId:'due',scheduleId:'due',status:'assigned',createdAt:serverTimestamp(),updatedAt:serverTimestamp(),...extra});
  batch.update(doc(store,'exerciseSchedules','due'),{status:'activated',updatedAt:serverTimestamp()});
  batch.set(doc(store,'users','patient','notifications','schedule_due'),{senderId:'patient',read:false,createdAt:serverTimestamp(),title:'Exercise session available',data:{type:'session_assigned',patientId:'patient',doctorId:'doctor',scheduleId:'due'}});
  return batch.commit();
 }
 await assertFails(activate());
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{status:'completed'}));
 await assertFails(activate({exercises:[{exercise:'elbow_flexion',targetCorrectReps:100}]}));
 await assertSucceeds(activate());
 assert.equal((await getDoc(doc(db('patient'),'exerciseAssignments','patient'))).data().sourceScheduleId,'due');
 await assertFails(activate());
});
test('unpublished or expired schedules cannot be activated and patients cannot clear admin decisions',async()=>{
 await env.withSecurityRulesDisabled(async(c)=>{
  const store=c.firestore();
  await setDoc(doc(store,'exerciseScheduleSeries','unfinished'),{patientId:'patient',doctorId:'doctor',status:'preparing'});
  await setDoc(doc(store,'exerciseSchedules','unpublished'),{patientId:'patient',doctorId:'doctor',seriesId:'unfinished',managedSeries:true,sessionName:'Later',exercises:[],exerciseProgress:[],scheduledAt:past,expiresAt:future,status:'scheduled'});
  await updateDoc(doc(store,'exerciseAssignments','patient'),{status:'completed'});
 });
 const store=db('patient'); const schedule=(await getDoc(doc(store,'exerciseSchedules','unpublished'))).data();
 const batch=writeBatch(store);
 const {seriesId,managedSeries,...payload}=schedule;
 batch.set(doc(store,'exerciseAssignments','patient'),{...payload,sourceScheduleId:'unpublished',status:'assigned',createdAt:serverTimestamp(),updatedAt:serverTimestamp()});
 batch.update(doc(store,'exerciseSchedules','unpublished'),{status:'activated',updatedAt:serverTimestamp()});
 await assertFails(batch.commit());
 await env.withSecurityRulesDisabled(async(c)=>{
  await updateDoc(doc(c.firestore(),'exerciseScheduleSeries','unfinished'),{status:'ready'});
  await updateDoc(doc(c.firestore(),'exerciseSchedules','unpublished'),{expiresAt:past});
 });
 const expired=writeBatch(store);
 expired.set(doc(store,'exerciseAssignments','patient'),{...payload,expiresAt:past,sourceScheduleId:'unpublished',status:'assigned',createdAt:serverTimestamp(),updatedAt:serverTimestamp()});
 expired.update(doc(store,'exerciseSchedules','unpublished'),{status:'activated',updatedAt:serverTimestamp()});
 await assertFails(expired.commit());
 await assertFails(updateDoc(doc(store,'users','patient'),{rejectionReason:'',removedAt:serverTimestamp()}));
 await assertSucceeds(updateDoc(doc(db('admin'),'users','patient'),{status:'rejected',accountActive:false,rejectionReason:'Review required'}));
 await assertFails(getDoc(doc(store,'exerciseAssignments','patient')));
});

test('expired paused assignment and recording are archived atomically and cannot resume',async()=>{
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{status:'paused',scheduledAt:past}));
 const store=db('patient'), ref=doc(store,'exerciseAssignments','patient');
 const data=(await getDoc(ref)).data();
 const batch=writeBatch(store);
 const terminal={status:'expired',expiredAt:serverTimestamp(),updatedAt:serverTimestamp()};
 batch.set(doc(store,'exerciseAssignments','patient','archive','original'),{...data,...terminal,archiveId:'original',archivedAt:serverTimestamp()});
 batch.update(ref,terminal);
 batch.update(doc(store,'assessmentSessions','patient_existing'),{...terminal,lastUpdatedAt:serverTimestamp()});
 await assertSucceeds(batch.commit());
 await assertFails(updateDoc(ref,{status:'in_progress'}));
 await assertFails(updateDoc(doc(store,'assessmentSessions','patient_existing'),{status:'active'}));
 await assertSucceeds(getDoc(doc(store,'exerciseAssignments','patient','archive','original')));
 await assertFails(updateDoc(doc(store,'exerciseAssignments','patient','archive','original'),{status:'assigned'}));
});

test('patient cannot expire a fresh session or extend its deadline',async()=>{
 const ref=doc(db('patient'),'exerciseAssignments','patient');
 await assertFails(updateDoc(ref,{status:'expired',expiredAt:serverTimestamp(),updatedAt:serverTimestamp()}));
 await assertFails(updateDoc(ref,{expiresAt:Timestamp.fromMillis(Date.now()+86400000)}));
 await assertFails(updateDoc(ref,{sessionId:'patient_different'}));
});

test('flexible schedule allows a late start and keeps its first deadline on resume',async()=>{
 const oldStart=Timestamp.fromMillis(Date.now()-4*3600000);
 const nextStart=Timestamp.fromMillis(Date.now()+15*60000);
 const current={patientId:'patient',doctorId:'doctor',sessionName:'Morning',exercises:[{exercise:'heel_slide',targetCorrectReps:3}],
  exerciseProgress:[],scheduledAt:oldStart,expiresAt:Timestamp.fromMillis(oldStart.toMillis()+86400000),sessionPolicy:2,status:'scheduled'};
 await env.withSecurityRulesDisabled(async(c)=>{
  const store=c.firestore();
  await updateDoc(doc(store,'exerciseAssignments','patient'),{status:'completed'});
  await setDoc(doc(store,'exerciseSchedules','morning'),current);
  await setDoc(doc(store,'exerciseSchedules','afternoon'),{...current,scheduledAt:nextStart,
   expiresAt:Timestamp.fromMillis(nextStart.toMillis()+86400000)});
 });
 const store=db('patient'), assignment=doc(store,'exerciseAssignments','patient');
 const schedule=doc(store,'exerciseSchedules','morning');
 const recording=doc(store,'assessmentSessions','patient_flex');
 const activate=writeBatch(store);
 activate.set(assignment,{...current,status:'assigned',sourceScheduleId:'morning',scheduleId:'morning',
  nextScheduleId:'afternoon',createdAt:serverTimestamp(),updatedAt:serverTimestamp()});
 activate.update(schedule,{status:'activated',updatedAt:serverTimestamp()});
 await assertSucceeds(activate.commit());
 await assertFails(updateDoc(assignment,{status:'in_progress',sessionId:'patient_flex',startedAt:serverTimestamp()}));
 const firstStart=writeBatch(store);
 firstStart.set(recording,{sessionId:'patient_flex',patientId:'patient',doctorId:'doctor',status:'active',practice:false,
  recordingConsentVersion:version,safetyConfirmedAt:serverTimestamp(),startedAt:serverTimestamp()});
 firstStart.update(assignment,{status:'in_progress',sessionId:'patient_flex',startedAt:serverTimestamp()});
 await assertSucceeds(firstStart.commit());
 const started=(await getDoc(assignment)).data().startedAt;
 await assertFails(updateDoc(assignment,{startedAt:serverTimestamp()}));
 await assertSucceeds(updateDoc(assignment,{status:'paused',totalCompletedReps:2}));
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseSchedules','afternoon'),{scheduledAt:recent}));
 const resume=writeBatch(store);
 resume.update(assignment,{status:'in_progress'});
 resume.update(recording,{status:'active',totalReps:2});
 await assertSucceeds(resume.commit());
 assert.deepEqual((await getDoc(assignment)).data().startedAt,started);

 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{startedAt:past}));
 await assertFails(updateDoc(assignment,{status:'in_progress',totalCompletedReps:3}));
 const archive=doc(store,'exerciseAssignments','patient','archive','morning');
 const expired=writeBatch(store);
 const record=(await getDoc(assignment)).data();
 const terminal={status:'expired',expiredAt:serverTimestamp(),updatedAt:serverTimestamp()};
 expired.set(archive,{...record,...terminal,archiveId:'morning',archivedAt:serverTimestamp()});
 expired.update(assignment,terminal);
 expired.update(recording,{...terminal,lastUpdatedAt:serverTimestamp()});
 expired.update(schedule,{status:'expired',updatedAt:serverTimestamp()});
 await assertSucceeds(expired.commit());
 assert.equal((await getDoc(archive)).data().totalCompletedReps,2);
});

test('flexible untouched session is superseded only by a real published follow-up',async()=>{
 const oldStart=Timestamp.fromMillis(Date.now()-4*3600000);
 const current={patientId:'patient',doctorId:'doctor',scheduledAt:oldStart,expiresAt:future,sessionPolicy:2,status:'scheduled'};
 await env.withSecurityRulesDisabled(async(c)=>{
  const store=c.firestore();
  await setDoc(doc(store,'exerciseSchedules','morning'),current);
  await setDoc(doc(store,'exerciseSchedules','afternoon'),{...current,scheduledAt:recent,managedSeries:true,seriesId:'next_series'});
  await setDoc(doc(store,'exerciseScheduleSeries','next_series'),{patientId:'patient',doctorId:'doctor',status:'preparing'});
  await setDoc(doc(store,'exerciseSchedules','unrelated'),{...current,patientId:'otherPatient',scheduledAt:recent});
  await setDoc(doc(store,'exerciseAssignments','patient'),{...current,status:'assigned',assignmentId:'morning'});
 });
 const store=db('patient'), schedule=doc(store,'exerciseSchedules','morning');
 const assignment=doc(store,'exerciseAssignments','patient');
 const missed=(id)=>({status:'missed',updatedAt:serverTimestamp(),supersededByScheduleId:id});
 await assertFails(updateDoc(schedule,missed('afternoon')));
 await assertFails(updateDoc(schedule,missed('unrelated')));
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseScheduleSeries','next_series'),{status:'ready'}));
 await assertSucceeds(updateDoc(schedule,missed('afternoon')));
 const record=(await getDoc(assignment)).data();
 const batch=writeBatch(store);
 const terminal={...missed('afternoon'),status:'expired',expiredAt:serverTimestamp()};
 batch.set(doc(store,'exerciseAssignments','patient','archive','morning'),{...record,...terminal,archiveId:'morning',archivedAt:serverTimestamp()});
 batch.update(assignment,terminal);
 await assertSucceeds(batch.commit());
});

test('assigned doctor cancels paused work and recording; queued patient progress cannot resurrect it',async()=>{
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{status:'paused'}));
 const store=db('doctor'), ref=doc(store,'exerciseAssignments','patient'), data=(await getDoc(ref)).data();
 const terminal={status:'cancelled',cancelledBy:'doctor',cancelledAt:serverTimestamp(),updatedAt:serverTimestamp()};
 const batch=writeBatch(store);
 batch.set(doc(store,'exerciseAssignments','patient','archive','original'),{...data,...terminal,archiveId:'original',archivedAt:serverTimestamp()});
 batch.update(ref,terminal);
 batch.update(doc(store,'assessmentSessions','patient_existing'),{...terminal,lastUpdatedAt:serverTimestamp()});
 await assertSucceeds(batch.commit());
 await assertFails(updateDoc(doc(db('patient'),'exerciseAssignments','patient'),{status:'paused',totalCompletedReps:20}));
 await assertFails(updateDoc(doc(db('patient'),'assessmentSessions','patient_existing'),{status:'active'}));
 await assertFails(updateDoc(doc(db('otherDoctor'),'exerciseAssignments','patient'),terminal));
});

test('a new assignment does not permit updates to an old unfinished recording',async()=>{
 await env.withSecurityRulesDisabled(c=>updateDoc(doc(c.firestore(),'exerciseAssignments','patient'),{assignmentId:'new',sessionId:'patient_other'}));
 await assertFails(updateDoc(doc(db('patient'),'assessmentSessions','patient_existing'),{status:'active'}));
});


test('admin cannot convert patient accounts into clinician or admin accounts', async()=>{
 for (const role of ['doctor','pending_doctor','admin']) await assertFails(updateDoc(doc(db('admin'),'users','patient'),{role}));
 await assertFails(updateDoc(doc(db('admin'),'users','doctor'),{role:'patient'}));
 await assertSucceeds(updateDoc(doc(db('admin'),'users','pending'),{role:'doctor',isApproved:true}));
 await assertSucceeds(updateDoc(doc(db('admin'),'users','doctor'),{role:'pending_doctor',isApproved:false}));
});

test('admin resolves legacy grievance and notifies patient atomically; patient can reopen and resolve',async()=>{
 await env.withSecurityRulesDisabled(c=>setDoc(doc(c.firestore(),'supportTickets','legacyTicket'),{userId:'patient',status:'open',category:'Other'}));
 const store=db('admin'); const batch=writeBatch(store);
 batch.update(doc(store,'supportTickets','legacyTicket'),{status:'resolved',resolvedBy:'admin',resolvedAt:serverTimestamp(),updatedAt:serverTimestamp()});
 batch.set(doc(store,'users','patient','notifications','resolved'),{senderId:'admin',read:false,title:'Help request resolved',body:'Resolved',createdAt:serverTimestamp(),data:{type:'support_resolved',ticketId:'legacyTicket'}});
 await assertSucceeds(batch.commit());
 await assertSucceeds(updateDoc(doc(db('patient'),'supportTickets','legacyTicket'),{status:'open',reopenedAt:serverTimestamp(),updatedAt:serverTimestamp()}));
 await assertSucceeds(updateDoc(doc(db('patient'),'supportTickets','legacyTicket'),{status:'resolved',resolvedBy:'patient',resolvedAt:serverTimestamp(),updatedAt:serverTimestamp()}));
 await assertFails(updateDoc(doc(db('otherPatient'),'supportTickets','legacyTicket'),{status:'open'}));
});

// --- Per-exercise skip data (stored inside array entries; no new top-level fields) ---
const skipEntry=(extra={})=>({exercise:'heel_slide',name:'Heel Slide',targetCorrectReps:10,completedCorrectReps:2,completedTotalReps:3,status:'skipped',skipReason:'swelling_or_bleed',skippedAt:Timestamp.now(),...extra});
const doneEntry=()=>({exercise:'squat',name:'Squat',targetCorrectReps:5,completedCorrectReps:5,completedTotalReps:6,status:'completed'});
const liveEntry=()=>({exercise:'elbow_flexion_extension',name:'Elbow Flexion',targetCorrectReps:8,completedCorrectReps:0,completedTotalReps:0,status:'in_progress'});

test('skip: mid-session progress sync with a skipped exercise entry is accepted',async()=>{
 const store=db('patient');const batch=writeBatch(store);
 const progress=[doneEntry(),skipEntry({skipNote:'x'.repeat(200)}),liveEntry()];
 batch.set(doc(store,'exerciseAssignments','patient'),{status:'in_progress',sessionId:'patient_existing',currentExerciseIndex:2,currentExercise:'elbow_flexion_extension',completedCorrectReps:7,totalCompletedReps:9,progressPercentage:30,exerciseProgress:progress,lastUpdatedAt:serverTimestamp()},{merge:true});
 batch.set(doc(store,'assessmentSessions','patient_existing'),{status:'active',exercises:progress,totalReps:9,totalCorrectReps:7,lastUpdatedAt:serverTimestamp()},{merge:true});
 await assertSucceeds(batch.commit());
 const saved=(await getDoc(doc(store,'exerciseAssignments','patient'))).data().exerciseProgress;
 assert.equal(saved[1].status,'skipped');assert.equal(saved[1].skipReason,'swelling_or_bleed');
});

test('skip: completing a session with a skipped exercise is accepted in one batch',async()=>{
 const store=db('patient');const batch=writeBatch(store);
 const progress=[doneEntry(),skipEntry({skipReason:'pain'})];
 batch.set(doc(store,'exerciseAssignments','patient'),{status:'completed',completedCorrectReps:7,totalCompletedReps:9,progressPercentage:100,exerciseProgress:progress,completedAt:serverTimestamp(),lastUpdatedAt:serverTimestamp(),updatedAt:serverTimestamp()},{merge:true});
 batch.set(doc(store,'assessmentSessions','patient_existing'),{status:'completed',exercises:progress,totalReps:9,totalCorrectReps:7,completedAt:serverTimestamp(),endedAt:serverTimestamp()},{merge:true});
 await assertSucceeds(batch.commit());
 assert.equal((await getDoc(doc(store,'assessmentSessions','patient_existing'))).data().exercises[1].skipReason,'pain');
});

test('skip: completing a session where every exercise was skipped is accepted',async()=>{
 const store=db('patient');const batch=writeBatch(store);
 const progress=[skipEntry({completedCorrectReps:0,completedTotalReps:0,skipReason:'tired'}),skipEntry({exercise:'squat',name:'Squat',completedCorrectReps:0,completedTotalReps:0,skipReason:'other',skipNote:'no space'})];
 batch.set(doc(store,'exerciseAssignments','patient'),{status:'completed',completedCorrectReps:0,totalCompletedReps:0,progressPercentage:100,exerciseProgress:progress,completedAt:serverTimestamp(),lastUpdatedAt:serverTimestamp(),updatedAt:serverTimestamp()},{merge:true});
 batch.set(doc(store,'assessmentSessions','patient_existing'),{status:'completed',exercises:progress,totalReps:0,totalCorrectReps:0,completedAt:serverTimestamp(),endedAt:serverTimestamp()},{merge:true});
 await assertSucceeds(batch.commit());
});

test('skip: rules stay strict; patient still cannot add forbidden top-level skip/report fields',async()=>{
 const store=db('patient');
 await assertFails(updateDoc(doc(store,'exerciseAssignments','patient'),{skippedExercises:[skipEntry()]}));
 await assertFails(updateDoc(doc(store,'assessmentSessions','patient_existing'),{report:{skipped:1}}));
 const batch=writeBatch(store);
 batch.set(doc(store,'exerciseAssignments','patient'),{status:'completed',exerciseProgress:[skipEntry()],skippedExercises:['heel_slide'],completedAt:serverTimestamp(),updatedAt:serverTimestamp()},{merge:true});
 batch.set(doc(store,'assessmentSessions','patient_existing'),{status:'completed',exercises:[skipEntry()],completedAt:serverTimestamp()},{merge:true});
 await assertFails(batch.commit());
});
