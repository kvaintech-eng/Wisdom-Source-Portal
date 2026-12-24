import { useEffect, useState, type ChangeEvent } from 'react';
import {
  previewResultRows,
  getDraftMatrixStatus,
  type DraftResultReference,
  type ImportStudent,
  type ImportSubject,
  type ResultImportRow,
} from '../domain/result-import';
import { parseCsvRows } from '../domain/csv';
import { supabase } from '../lib/supabase';

interface StudentRecord extends ImportStudent {
  readonly fullName: string;
}

interface AssessmentRecord extends ImportSubject {
  readonly schemaId: string;
  readonly version: number;
}

interface EnrollmentRecord {
  readonly id: string;
  readonly studentId: string;
}

interface ImportPreview {
  readonly fileName: string;
  readonly sha256: string;
  readonly rows: readonly ResultImportRow[];
  readonly errors: readonly string[];
}
interface DraftContext {
  readonly classId: string;
  readonly sessionId: string;
  readonly stream: string | null;
  readonly termId: string;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null;
}

function getImportErrorMessage(error: {
  code?: string;
  details?: string | null;
  message: string;
}): string {
  const message = error.message.toLocaleLowerCase();
  const details = error.details?.toLocaleLowerCase() ?? '';
  if (error.code === '23505') {
    const constraintMatch = `${error.message} ${error.details ?? ''}`
      .match(/constraint ["']?([a-z0-9_]+)["']?/i);
    const constraint = constraintMatch?.[1];
    if (constraint === 'result_import_batches_context_stream_hash_idx'
      || (constraint?.includes('result_import_batches')
        && constraint.includes('content_sha256'))) {
      return 'This exact results file has already been imported for the selected class and term. The transaction was rolled back. Check the saved drafts and publication history before taking further action.';
    }
    if (constraint?.includes('results_one_draft_per_enrollment_schema')) {
      return 'The database found an existing draft while saving these marks (unique draft conflict). The transaction was rolled back. If replacement was checked, do not retry; ask the administrator to investigate a concurrent import or a draft that was not removed.';
    }
    return `The database rejected a duplicate record (error code 23505${constraint ? `, constraint ${constraint}` : ''}). The transaction was rolled back. Do not retry until this constraint has been checked.`;
  }
  if (message.includes('already been imported')
    || details.includes('result_import_batches_class_id_session_id_term_id_content_sha256_key')) {
    return 'This exact results file was already imported for the selected class and term. Do not retry the same file; check the import and publication history first.';
  }
  if (message.includes('confirm replacement')) {
    return 'Draft marks already exist for one or more rows. Review the file, check the replacement confirmation, and import again.';
  }
  if (message.includes('correction') || message.includes('reason')) {
    return 'At least one row changes a previously published mark. Enter a correction reason, then import again.';
  }
  if (message.includes('unknown subject') || message.includes('configured maximum')
    || message.includes('assessment maximum')) {
    return 'A mark or subject no longer matches the configured assessment maximums. Verify the class, term, and configured maximums, then validate the file again.';
  }
  if (message.includes('active enrollment') || message.includes('valid enrollment')) {
    return 'A learner in the file is not actively enrolled in the selected class and session. Check the roster and selected class/session.';
  }
  if (message.includes('duplicate learner and subject')
    || message.includes('duplicate learner-subject')) {
    return 'The file contains the same learner and subject more than once. Remove duplicate rows and validate it again.';
  }
  if (error.code && /^[A-Z0-9]{5}$/.test(error.code)) {
    return `The database rejected the import (error code ${error.code}); this import transaction was rolled back. Share the code with the administrator before retrying.`;
  }
  return 'The import could not be confirmed because of a connection or server response issue. Check import history before retrying to avoid duplicate records.';
}

function parseStudents(value: unknown): StudentRecord[] | null {
  if (!Array.isArray(value)) return null;
  const students: StudentRecord[] = [];
  for (const row of value) {
    if (!isRecord(row)
      || typeof row.id !== 'string'
      || typeof row.serial !== 'string'
      || typeof row.full_name !== 'string') {
      return null;
    }
    students.push({ id: row.id, serial: row.serial, fullName: row.full_name });
  }
  return students;
}

function parseEnrollments(value: unknown): EnrollmentRecord[] | null {
  if (!Array.isArray(value)) return null;
  const enrollments: EnrollmentRecord[] = [];
  for (const row of value) {
    if (!isRecord(row) || typeof row.id !== 'string' || typeof row.student_id !== 'string') {
      return null;
    }
    enrollments.push({ id: row.id, studentId: row.student_id });
  }
  return enrollments;
}

function parseDraftReferences(value: unknown): DraftResultReference[] | null {
  if (!Array.isArray(value)) return null;
  const drafts: DraftResultReference[] = [];
  for (const row of value) {
    if (!isRecord(row)
      || typeof row.enrollment_id !== 'string'
      || typeof row.schema_id !== 'string') {
      return null;
    }
    drafts.push({ enrollmentId: row.enrollment_id, schemaId: row.schema_id });
  }
  return drafts;
}

function parseAssessments(value: unknown): AssessmentRecord[] | null {
  if (!Array.isArray(value)) return null;
  const newestBySubject = new Map<string, AssessmentRecord>();
  for (const row of value) {
    if (!isRecord(row)
      || typeof row.id !== 'string'
      || typeof row.subject_id !== 'string'
      || typeof row.ca_maximum !== 'number'
      || typeof row.exam_maximum !== 'number'
      || typeof row.version !== 'number') {
      return null;
    }
    const relatedSubject = Array.isArray(row.subjects) ? row.subjects[0] : row.subjects;
    if (!isRecord(relatedSubject)
      || typeof relatedSubject.id !== 'string'
      || typeof relatedSubject.name !== 'string'
      || relatedSubject.id !== row.subject_id) {
      return null;
    }
    const current = newestBySubject.get(row.subject_id);
    if (!current || row.version > current.version) {
      newestBySubject.set(row.subject_id, {
        id: row.subject_id,
        name: relatedSubject.name,
        caMaximum: row.ca_maximum,
        examMaximum: row.exam_maximum,
        schemaId: row.id,
        version: row.version,
      });
    }
  }
  return [...newestBySubject.values()];
}

function sha256Hex(bytes: ArrayBuffer): Promise<string> {
  return crypto.subtle.digest('SHA-256', bytes).then((hash) =>
    Array.from(new Uint8Array(hash), (byte) => byte.toString(16).padStart(2, '0')).join(''));
}

export default function ResultsImportPanel({
  classId,
  isSeniorSecondary,
  sessionId,
  stream,
  termId,
}: {
  classId: string;
  isSeniorSecondary: boolean;
  sessionId: string;
  stream: string | null;
  termId: string;
}) {
  const [file, setFile] = useState<File | null>(null);
  const [preview, setPreview] = useState<ImportPreview | null>(null);
  const [replaceDraftsConfirmed, setReplaceDraftsConfirmed] = useState(false);
  const [correctionReason, setCorrectionReason] = useState('');
  const [isPreviewing, setIsPreviewing] = useState(false);
  const [isImporting, setIsImporting] = useState(false);
  const [isPublishing, setIsPublishing] = useState(false);
  const [draftsSaved, setDraftsSaved] = useState(false);
  const [draftContext, setDraftContext] = useState<DraftContext | null>(null);
  const [commentStudents, setCommentStudents] = useState<StudentRecord[]>([]);
  const [draftMatrixStatus, setDraftMatrixStatus] = useState<{
    savedCount: number;
    expectedCount: number;
  } | null>(null);
  const [fileAlreadyImported, setFileAlreadyImported] = useState(false);
  const [teacherComments, setTeacherComments] = useState<Record<string, string>>({});
  const [message, setMessage] = useState('');
  const [error, setError] = useState('');

  useEffect(() => {
    setFile(null);
    setPreview(null);
    setCommentStudents([]);
    setDraftMatrixStatus(null);
    setFileAlreadyImported(false);
    setReplaceDraftsConfirmed(false);
    setCorrectionReason('');
    setError('');
    setMessage('');
  }, [classId, sessionId, stream, termId]);

  function handleFileChange(event: ChangeEvent<HTMLInputElement>) {
    const selectedFile = event.target.files?.[0] ?? null;
    setFile(selectedFile);
    setPreview(null);
    setCommentStudents([]);
    setDraftMatrixStatus(null);
    setFileAlreadyImported(false);
    setReplaceDraftsConfirmed(false);
    setCorrectionReason('');
    setTeacherComments({});
    setMessage('');
    setError('');
  }

  const draftContextMatchesSelection = Boolean(draftContext
    && draftContext.classId === classId
    && draftContext.sessionId === sessionId
    && draftContext.stream === stream
    && draftContext.termId === termId);

  async function loadPreview() {
    if (!supabase || !file || !classId || !sessionId || !termId) {
      setError('Select a class, session, term, and results file first.');
      return;
    }
    const fileName = file.name.toLowerCase();
    const isCsv = fileName.endsWith('.csv');
    const isXlsx = fileName.endsWith('.xlsx');
    if ((!isCsv && !isXlsx) || file.size === 0 || file.size > 2 * 1024 * 1024) {
      setError('Select a non-empty CSV or XLSX file no larger than 2 MB.');
      return;
    }

    setIsPreviewing(true);
    setError('');
    setMessage('');
    setPreview(null);
    try {
      let resultRows: readonly (readonly unknown[])[];
      if (isXlsx) {
        const { readSheet } = await import('read-excel-file/browser');
        resultRows = await readSheet(file);
        if (resultRows.length - 1 > 10_000) {
          setError('The file exceeds the 10,000 result-row limit.');
          return;
        }
      } else {
        const csvContent = (await file.text()).replace(/^\uFEFF/, '');
        resultRows = parseCsvRows(csvContent);
        if (resultRows.length - 1 > 10_000) {
          setError('The file exceeds the 10,000 result-row limit.');
          return;
        }
      }

      const enrollmentQuery = supabase
        .from('enrollments')
        .select('id,student_id')
        .eq('class_id', classId)
        .eq('session_id', sessionId)
        .eq('status', 'active');
      if (stream) enrollmentQuery.eq('stream', stream);
      else enrollmentQuery.is('stream', null);
      const { data: enrollmentData, error: enrollmentError } = await enrollmentQuery;
      if (enrollmentError) {
        setError('The selected class enrollments could not be verified.');
        return;
      }
      const enrollments = parseEnrollments(enrollmentData);
      if (!enrollments) {
        setError('The selected class enrollments returned an unexpected response.');
        return;
      }
      const studentIds = enrollments.map((enrollment) => enrollment.studentId);

      const [studentResult, assessmentResult] = await Promise.all([
        studentIds.length > 0
          ? supabase.from('students').select('id,serial,full_name').in('id', studentIds)
          : Promise.resolve({ data: [], error: null }),
        (() => {
          let assessmentQuery = supabase
            .from('assessment_schemas')
            .select('id,subject_id,ca_maximum,exam_maximum,version,subjects(id,name)')
            .eq('class_id', classId)
            .eq('session_id', sessionId)
            .eq('term_id', termId);
          if (stream) assessmentQuery = assessmentQuery.eq('stream', stream);
          else assessmentQuery = assessmentQuery.is('stream', null);
          return assessmentQuery;
        })(),
      ]);
      if (studentResult.error || assessmentResult.error) {
        setError('The class roster or configured subjects could not be loaded.');
        return;
      }
      const students = parseStudents(studentResult.data);
      const subjects = parseAssessments(assessmentResult.data);
      if (!students || !subjects) {
        setError('The class roster or assessment configuration returned unexpected data.');
        return;
      }
      if (subjects.length === 0) {
        setError('Configure at least one subject and assessment maximum before importing results.');
        return;
      }

      const resultPreview = previewResultRows(resultRows, students, subjects);
      const sha256 = await sha256Hex(await file.arrayBuffer());

      const batchQuery = supabase
        .from('result_import_batches')
        .select('id')
        .eq('class_id', classId)
        .eq('session_id', sessionId)
        .eq('term_id', termId)
        .eq('content_sha256', sha256);
      if (stream) batchQuery.eq('stream', stream);
      else batchQuery.is('stream', null);

      const [draftResult, batchResult] = await Promise.all([
        enrollments.length > 0 && subjects.length > 0
          ? supabase
            .from('results')
            .select('enrollment_id,schema_id')
            .eq('status', 'draft')
            .in('enrollment_id', enrollments.map((enrollment) => enrollment.id))
            .in('schema_id', subjects.map((subject) => subject.schemaId))
          : Promise.resolve({ data: [], error: null }),
        batchQuery.maybeSingle(),
      ]);
      if (draftResult.error || batchResult.error) {
        setError('The saved drafts or import history could not be checked. Try again before importing or publishing.');
        return;
      }
      const draftReferences = parseDraftReferences(draftResult.data);
      if (!draftReferences) {
        setError('Saved draft data returned an unexpected response.');
        return;
      }

      const draftStatus = getDraftMatrixStatus(
        enrollments.map((enrollment) => enrollment.id),
        subjects.map((subject) => subject.schemaId),
        draftReferences,
      );
      const hasSavedDrafts = draftStatus.savedCount > 0;
      const hasCompleteDrafts = draftStatus.expectedCount > 0
        && draftStatus.savedCount === draftStatus.expectedCount;
      const importedBatch = isRecord(batchResult.data) && typeof batchResult.data.id === 'string';

      setPreview({
        fileName: file.name,
        sha256,
        rows: resultPreview.rows,
        errors: resultPreview.errors,
      });
      setCommentStudents(students);
      setDraftMatrixStatus(draftStatus);
      setFileAlreadyImported(importedBatch);
      if (hasSavedDrafts) {
        setDraftsSaved(true);
        setDraftContext({ classId, sessionId, stream, termId });
      } else if (draftContextMatchesSelection) {
        setDraftsSaved(false);
        setDraftContext(null);
      }
      if (importedBatch) {
        setMessage(hasCompleteDrafts
          ? 'This file was already imported and all marks are saved as drafts. Add teacher comments below and publish without importing again.'
          : `This file was already imported. ${draftStatus.savedCount} of ${draftStatus.expectedCount} required draft marks are currently saved.`);
      } else if (hasSavedDrafts) {
        setMessage(
          `${draftStatus.savedCount} of ${draftStatus.expectedCount} required draft marks are saved. `
          + 'Teacher comments apply to these saved marks; import only if you need to add or replace marks.',
        );
      }
    } catch {
      setError('The CSV or XLSX file could not be read or validated. Check the file and try again.');
    } finally {
      setIsPreviewing(false);
    }
  }

  async function importDrafts() {
    if (!supabase || !preview || preview.rows.length === 0 || preview.errors.length > 0 || isImporting) return;
    setIsImporting(true);
    setError('');
    setMessage('');
    try {
      const { error: importError } = await supabase.rpc(
        isSeniorSecondary ? 'save_stream_result_drafts' : 'save_result_drafts',
        {
          p_class_id: classId,
          p_session_id: sessionId,
          ...(isSeniorSecondary ? { p_stream: stream } : {}),
          p_term_id: termId,
          p_file_name: preview.fileName,
          p_sha256: preview.sha256,
          p_rows: preview.rows.map((row) => ({
            student_id: row.student_id,
            subject_id: row.subject_id,
            ca_mark: row.ca_mark,
            exam_mark: row.exam_mark,
          })),
          p_confirm_replace: replaceDraftsConfirmed,
          p_correction_reason: correctionReason.trim() || null,
        },
      );
      if (importError) {
        setError(getImportErrorMessage(importError));
        return;
      }
      setDraftsSaved(true);
      setDraftContext({ classId, sessionId, stream, termId });
      setFileAlreadyImported(true);
      setDraftMatrixStatus(null);
      setTeacherComments({});
      setMessage(`${preview.rows.length} result rows were saved as drafts. Publish only after reviewing the complete class results.`);
    } catch {
      setError('The results could not be imported. Check your connection and try again.');
    } finally {
      setIsImporting(false);
    }
  }

  async function publishResults() {
    if (!supabase || !classId || !sessionId || !termId || isPublishing) return;
    if (draftContext && !draftContextMatchesSelection) return;
    const publicationContext = draftContext ?? { classId, sessionId, stream, termId };
    const confirmed = window.confirm(
      `Publish the complete ${isSeniorSecondary ? `${stream} stream` : 'class'} results for the selected class, session, and term? The server will verify that every active learner has marks for every configured subject. Published results are visible to students and parents and cannot be edited in place.`,
    );
    if (!confirmed) return;

    setIsPublishing(true);
    setError('');
    setMessage('');
    try {
      const { error: publishError } = await supabase.rpc(
        isSeniorSecondary ? 'publish_stream_class_results' : 'publish_class_results',
        {
          p_class_id: publicationContext.classId,
          p_session_id: publicationContext.sessionId,
          ...(isSeniorSecondary ? { p_stream: publicationContext.stream } : {}),
          p_term_id: publicationContext.termId,
          p_teacher_comments: Object.fromEntries(
            Object.entries(teacherComments)
              .map(([studentId, comment]) => [studentId, comment.trim()])
              .filter(([, comment]) => comment.length > 0),
          ),
        },
      );
      if (publishError) {
        setError(`The results were not published: ${publishError.message}`);
      } else {
        setDraftsSaved(false);
        setDraftContext(null);
        setTeacherComments({});
        setPreview(null);
        setFile(null);
        setMessage(isSeniorSecondary
          ? 'Stream results were published. Overall class positions are finalized when all active streams have published; earlier stream reports are automatically reissued then.'
          : 'Class results were published. Students and linked parents can now view their report cards.');
      }
    } catch {
      setError('The results were not published. Check your connection and try again.');
    } finally {
      setIsPublishing(false);
    }
  }

  return (
    <section className="family-panel results-import-panel" aria-labelledby="results-import-heading">
      <div className="family-panel-heading">
        <div>
          <span className="eyebrow">Academic results</span>
          <h2 id="results-import-heading">Import and publish marks</h2>
        </div>
      </div>
      <p className="provisioning-context">
        {isSeniorSecondary ? `Importing for the ${stream} stream only. ` : ''}
        CSV or the first XLSX worksheet must use columns <code>serial,subject,ca,exam</code>.
        Use exact learner serials and configured subject names. Marks are checked against each
        subject’s maximum. Optional teacher comments become part of each immutable report-card revision.
      </p>
      <div className="results-import-controls">
        <label>
          <span className="field-label">Results CSV or XLSX file</span>
          <input
            accept=".csv,.xlsx,text/csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            className="text-field file-field"
            disabled={!classId || !sessionId || !termId || isPreviewing || isImporting || isPublishing}
            onChange={handleFileChange}
            type="file"
          />
        </label>
        <div className="results-file-actions">
          <a
            className="sign-out-button template-download"
            download="school-results-template.csv"
            href={`data:text/csv;charset=utf-8,${encodeURIComponent('serial,subject,ca,exam\r\n')}`}
          >
            Download CSV template
          </a>
          <button
            className="sign-out-button"
            disabled={!file || isPreviewing || isImporting || isPublishing}
            onClick={() => void loadPreview()}
            type="button"
          >
            {isPreviewing ? 'Validating file…' : 'Validate and preview'}
          </button>
        </div>
      </div>
      {draftsSaved && draftContext && (draftContext.classId !== classId
        || draftContext.sessionId !== sessionId || draftContext.stream !== stream
        || draftContext.termId !== termId) && (
        <p className="form-notice" role="status">
          Drafts remain saved for the class/session/term originally selected. Publishing below will apply to that saved selection.
        </p>
      )}
      {draftsSaved && !preview && (
        <div className="import-action-buttons">
          <button
            className="sign-out-button"
            disabled={
              !draftContextMatchesSelection
              || isPublishing
              || isImporting
            }
            onClick={() => void publishResults()}
            type="button"
          >
            {!draftContextMatchesSelection
              ? 'Return to the saved class/session/term to publish'
              : isPublishing ? 'Publishing class results…' : 'Publish class results'}
          </button>
        </div>
      )}
      {preview && (
        <div className="results-preview" aria-live="polite">
          <p className="preview-summary">
            {preview.errors.length > 0
              ? `${preview.errors.length} issue${preview.errors.length === 1 ? '' : 's'} found. Nothing will be imported until all are fixed.`
              : `${preview.rows.length} result rows validated successfully.`}
          </p>
          {draftsSaved && draftContextMatchesSelection && draftMatrixStatus && (
            <p className={draftMatrixStatus.savedCount === draftMatrixStatus.expectedCount
              ? 'success-notice'
              : 'form-notice'} role="status">
              {draftMatrixStatus.savedCount === draftMatrixStatus.expectedCount
                ? `All ${draftMatrixStatus.expectedCount} required marks are already saved as drafts. Add comments and publish without re-importing.`
                : `${draftMatrixStatus.savedCount} of ${draftMatrixStatus.expectedCount} required marks are saved as drafts. Complete the missing marks before publishing.`}
            </p>
          )}
          {preview.errors.length > 0 ? (
            <ul className="import-errors">
              {preview.errors.slice(0, 30).map((item) => <li key={item}>{item}</li>)}
              {preview.errors.length > 30 && (
                <li>And {preview.errors.length - 30} more issues; correct the file and validate it again.</li>
              )}
            </ul>
          ) : (
            <>
              <div className="attendance-table-wrap">
                <table className="attendance-table">
                  <thead>
                    <tr>
                      <th scope="col">Student</th>
                      <th scope="col">Subject</th>
                      <th scope="col">CA</th>
                      <th scope="col">Exam</th>
                    </tr>
                  </thead>
                  <tbody>
                    {preview.rows.slice(0, 100).map((row) => (
                      <tr key={`${row.student_id}-${row.subject_id}`}>
                        <td>{row.studentName} · {row.serial}</td>
                        <td>{row.subjectName}</td>
                        <td>{row.ca_mark}</td>
                        <td>{row.exam_mark}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
              {preview.rows.length > 100 && (
                <p className="selection-note">Showing the first 100 of {preview.rows.length} validated result rows.</p>
              )}
              {draftsSaved && draftContextMatchesSelection && (
                <div className="teacher-comments">
                  <h3>Teacher comments for report cards (optional)</h3>
                  {commentStudents.map((student) => (
                    <label key={student.id}>
                      <span className="field-label">{student.fullName} · {student.serial}</span>
                      <textarea
                        className="text-field update-textarea"
                        disabled={isImporting || isPublishing}
                        maxLength={500}
                        onChange={(event) => setTeacherComments((current) => ({
                          ...current,
                          [student.id]: event.target.value,
                        }))}
                        value={teacherComments[student.id] ?? ''}
                      />
                    </label>
                  ))}
                </div>
              )}
              <div className="import-confirmations">
                {!fileAlreadyImported && (
                  <>
                    <label className="confirmation-option">
                      <input
                        checked={replaceDraftsConfirmed}
                        disabled={isImporting || isPublishing}
                        onChange={(event) => setReplaceDraftsConfirmed(event.target.checked)}
                        type="checkbox"
                      />
                      <span>Confirm replacement if draft marks already exist for these learners and subjects.</span>
                    </label>
                    <label>
                      <span className="field-label">Correction reason (required if changing published marks)</span>
                      <input
                        className="text-field"
                        disabled={isImporting || isPublishing}
                        maxLength={500}
                        onChange={(event) => setCorrectionReason(event.target.value)}
                        value={correctionReason}
                      />
                    </label>
                  </>
                )}
                <div className="import-action-buttons">
                  {!fileAlreadyImported && (
                    <button
                      className="sign-in-button"
                      disabled={!replaceDraftsConfirmed || isImporting || isPublishing}
                      onClick={() => void importDrafts()}
                      type="button"
                    >
                      <span>{isImporting ? 'Saving result drafts…' : 'Import as drafts'}</span>
                    </button>
                  )}
                  <button
                    className="sign-out-button"
                    disabled={
                      !classId
                      || !sessionId
                      || !termId
                      || (Boolean(draftContext) && !draftContextMatchesSelection)
                      || isPublishing
                      || isImporting
                    }
                    onClick={() => void publishResults()}
                    type="button"
                  >
                    {draftContext && !draftContextMatchesSelection
                      ? 'Return to the saved class/session/term to publish'
                      : isPublishing ? 'Publishing class results…' : 'Publish class results'}
                  </button>
                </div>
              </div>
            </>
          )}
        </div>
      )}
      {error && <p className="form-notice" role="alert">{error}</p>}
      {message && <p className="success-notice" role="status">{message}</p>}
    </section>
  );
}
