package processor

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"mime"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/openmusicplayer/backend/internal/analyzer"
	"github.com/openmusicplayer/backend/internal/catalog"
	"github.com/openmusicplayer/backend/internal/db"
	"github.com/openmusicplayer/backend/internal/download"
	"github.com/openmusicplayer/backend/internal/matcher"
	"github.com/openmusicplayer/backend/internal/playlistimport"
	"github.com/openmusicplayer/backend/internal/storage"
)

var identityDesignationPattern = regexp.MustCompile(`(?i)(?:[\(\[]\s*(?:(?:[^\(\)\[\]]+?)\s+)?(?:remix|edit|mix|bootleg|flip|rework|mashup|vip|cover)\s*[\)\]]|.*\s[-–—]\s*(?:(?:[[:alnum:]][[:alnum:] ._'&-]*?)\s+)?(?:remix|edit|mix|bootleg|flip|rework|mashup|vip|cover)\s*$)`)

// ObjectStorage reads the exact object named by the canonical source.
type ObjectStorage interface {
	GetObject(ctx context.Context, key string) (io.ReadCloser, *storage.ObjectInfo, error)
}

type downloadStorage interface {
	ObjectStorage
	PutDownloadObject(ctx context.Context, key string, reader io.Reader, size int64, contentType string) error
	DeleteDownloadObject(ctx context.Context, key string) error
}

// metadataMatcher keeps matching testable at the processor boundary while the
// public configuration continues to accept the concrete matcher implementation.
type metadataMatcher interface {
	Match(context.Context, matcher.TrackMetadata) (*matcher.MatchOutput, error)
	MatchNonMusic(matcher.TrackMetadata) bool
}

// AnalysisStore is the audio-analysis persistence surface used by Processor.
type AnalysisStore interface {
	RequestAnalysisIfNeeded(ctx context.Context, trackID int64, provenance json.RawMessage) (bool, error)
	MarkAnalyzing(ctx context.Context, trackID int64, provenance json.RawMessage) error
	StoreResult(ctx context.Context, trackID int64, result db.AnalysisResult) error
	MarkFailed(ctx context.Context, trackID int64, errText string, provenance json.RawMessage) error
	MarkInterrupted(ctx context.Context, trackID int64, errText string, provenance json.RawMessage) error
	MarkUnsupported(ctx context.Context, trackID int64, errText string, provenance json.RawMessage) error
}

const (
	maxYTDLPOutputBytes             = 256 * 1024 * 1024
	maxYTDLPLogBytes                = 64 * 1024
	analysisQueueSize               = 256
	analysisShutdownRecoveryWorkers = 4
	analysisShutdownRecoveryReserve = time.Second
	analysisShutdownRecoveryTimeout = 2 * time.Second
	audioQualityProbeTimeout        = 45 * time.Second
	audioQualityRepairTimeout       = 45 * time.Second
	discardDownloadTimeout          = 5 * time.Second
)

type analysisTask struct {
	id            uint64
	request       analyzer.Request
	privateSource *db.PrivateImportSource
}

// Processor handles the full download and matching pipeline
type Processor struct {
	matcher                 metadataMatcher
	trackRepo               *db.TrackRepository
	libraryRepo             *db.LibraryRepository
	playlistRepo            *db.PlaylistRepository
	importRepo              *playlistimport.ImportRepository
	sourceRepo              *playlistimport.TrackSourceRepository
	playlistSourceRepo      *db.PlaylistSourceRepository
	analysisRepo            AnalysisStore
	analyzerClient          analyzer.Client
	analysisQueue           chan analysisTask
	analysisStop            chan struct{}
	analysisCtx             context.Context
	analysisCancel          context.CancelFunc
	analysisMu              sync.Mutex
	analysisTasks           sync.WaitGroup
	analysisWorkers         sync.WaitGroup
	analysisOutstanding     map[uint64]analyzer.Request
	privateAnalysisPending  map[int64]uint64
	analysisNextTaskID      uint64
	analysisStopping        bool
	requireAnalyzerIdentity bool
	expectedAnalyzer        string
	expectedAnalyzerVersion string
	storage                 downloadStorage
}

// ProcessorConfig holds configuration for the processor
type ProcessorConfig struct {
	Matcher                 *matcher.Matcher
	TrackRepo               *db.TrackRepository
	LibraryRepo             *db.LibraryRepository
	PlaylistRepo            *db.PlaylistRepository
	ImportRepo              *playlistimport.ImportRepository
	SourceRepo              *playlistimport.TrackSourceRepository
	PlaylistSourceRepo      *db.PlaylistSourceRepository
	AnalysisRepo            AnalysisStore
	AnalyzerClient          analyzer.Client
	AnalysisConcurrency     int
	RequireAnalyzerIdentity bool
	Storage                 downloadStorage
}

// New creates a new Processor instance
func New(config *ProcessorConfig) *Processor {
	analysisConcurrency := config.AnalysisConcurrency
	if analysisConcurrency <= 0 {
		analysisConcurrency = 1
	}
	if analysisConcurrency > 4 {
		analysisConcurrency = 4
	}
	processor := &Processor{
		trackRepo:               config.TrackRepo,
		libraryRepo:             config.LibraryRepo,
		playlistRepo:            config.PlaylistRepo,
		importRepo:              config.ImportRepo,
		sourceRepo:              config.SourceRepo,
		playlistSourceRepo:      config.PlaylistSourceRepo,
		analysisRepo:            config.AnalysisRepo,
		analyzerClient:          config.AnalyzerClient,
		requireAnalyzerIdentity: config.RequireAnalyzerIdentity,
		storage:                 config.Storage,
	}
	if config.Matcher != nil {
		processor.matcher = config.Matcher
	}
	if processor.analysisRepo != nil && processor.analyzerClient != nil {
		processor.analysisCtx, processor.analysisCancel = context.WithCancel(context.Background())
		processor.analysisQueue = make(chan analysisTask, analysisQueueSize)
		processor.analysisStop = make(chan struct{})
		processor.analysisOutstanding = make(map[uint64]analyzer.Request)
		processor.privateAnalysisPending = make(map[int64]uint64)
		for range analysisConcurrency {
			processor.analysisWorkers.Add(1)
			go func() {
				defer processor.analysisWorkers.Done()
				processor.analysisWorker()
			}()
		}
	}
	return processor
}

// ProcessResult contains the result of processing a download job
type ProcessResult struct {
	TrackID     int64
	Verified    bool
	Suggestions []matcher.MatchResult
}

// Process handles a download job through the full pipeline
func (p *Processor) Process(ctx context.Context, job *download.DownloadJob, progress func(int)) (err error) {
	defer func() {
		if err != nil {
			p.markPlaylistImportFailed(ctx, job, err)
		}
	}()
	log.Printf("Processing job %s: downloading from %s", job.ID, job.URL)
	progress(5)

	metadata, err := p.downloadAndStore(ctx, job)
	if err != nil {
		return fmt.Errorf("download failed: %w", err)
	}
	progress(50)

	log.Printf("Processing job %s: creating track record", job.ID)
	job.Status = download.StatusProcessing
	track, isNew, err := p.createTrack(ctx, job, metadata)
	unused := err == nil && !isNew && track.StorageKey.String != metadata.StorageKey
	if metadata.pendingImport && (err != nil || unused) {
		// A retry may have already committed without a shared download.
		// Quarantine only this attempt; never a cache hit or a committed PUT.
		p.abandonDownload(ctx, metadata.shared.Key, true, true)
	} else if metadata.shared.Key == "" && (errors.Is(err, db.ErrImportReplayMismatch) || unused) {
		// A distinct key is exclusively owned by this attempt and was not
		// adopted. A replay refusal precedes writes; never delete on an uncertain ACK.
		cleanupCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), discardDownloadTimeout)
		if err := p.storage.DeleteDownloadObject(cleanupCtx, metadata.StorageKey); err != nil {
			log.Printf("Warning: unable to discard duplicate audio for job %s: %v", job.ID, err)
		}
		cancel()
	}
	if err != nil {
		return fmt.Errorf("track creation failed: %w", err)
	}
	if !isNew && !hasCompleteAudioQuality(track) {
		// A duplicate download resolves to the existing track and therefore must
		// probe that track's referenced object, not the newly downloaded bytes.
		if _, err := p.RepairAudioQuality(ctx, track); err != nil {
			log.Printf("Warning: existing track %d audio quality backfill failed: %v", track.ID, err)
		} else {
			track, err = p.trackRepo.GetByID(ctx, track.ID)
			if err != nil {
				return fmt.Errorf("reload existing track after audio quality backfill: %w", err)
			}
		}
	}
	job.TrackID = &track.ID
	p.recordTrackSource(ctx, job, track.ID)
	progress(65)

	// A replay can discard a different rendition. Its provider metadata
	// must not drive a new match on the original recording.
	if p.matcher != nil && (metadata.importUpload == uuid.Nil || track.StoredSourceSHA256 == metadata.SourceFileHash) {
		// Keep the final seconds of the job for library and playlist writes.
		const attachmentReserve = 5 * time.Second
		matchCtx := ctx
		deadline, bounded := ctx.Deadline()
		if bounded {
			var cancel context.CancelFunc
			matchCtx, cancel = context.WithDeadline(ctx, deadline.Add(-attachmentReserve))
			defer cancel()
		}
		if matchCtx.Err() == nil {
			log.Printf("Processing job %s: running MusicBrainz matching", job.ID)
			if err := p.runMatching(matchCtx, track, metadata); err != nil {
				log.Printf("Warning: matching failed for job %s: %v", job.ID, err)
			}
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		// The deadline can pass before the cancellation timer runs.
		if bounded && time.Until(deadline) <= 0 {
			return context.DeadlineExceeded
		}
	}
	progress(80)

	log.Printf("Processing job %s: adding to library", job.ID)
	job.Status = download.StatusUploading
	if err := p.addToLibrary(ctx, job, track.ID); err != nil {
		return fmt.Errorf("library insertion failed: %w", err)
	}
	if err := p.attachTrackToPlaylistIntent(ctx, job, track.ID); err != nil {
		// Only the import intent reaches here: a pick swallows its own failures
		// because it owns nothing but membership. An import owns item state and
		// job counts, and nothing sweeps a stuck item — the job retry is the
		// only thing that reconciles one, so this must stay fatal.
		return fmt.Errorf("playlist attach failed: %w", err)
	}
	if _, err := p.SchedulePostStoreAnalysis(ctx, track, PostStoreDownload); err != nil {
		log.Printf("Warning: post-download analysis for track %d: %v", track.ID, err)
	}
	progress(95)

	log.Printf("Processing job %s: complete (track_id=%d, is_new=%v)", job.ID, track.ID, isNew)
	progress(100)
	return nil
}

// TrackMetadata holds extracted metadata from a download
type TrackMetadata struct {
	Title       string
	Artist      string
	Album       string
	Version     string
	RemixArtist string
	Uploader    string
	DurationMs  int
	SourceURL   string
	SourceType  string
	StorageKey  string
	// SourceFileHash is "sha256:<hex>" over the exact bytes uploaded to
	// StorageKey. It is the content identity derived artifacts (track_stems) key
	// off, so it must only ever describe bytes actually reachable at StorageKey.
	SourceFileHash   string
	FileSizeBytes    int64
	AudioQuality     AudioQuality
	PreselectedMBID  string
	Raw              map[string]interface{}
	Cleanup          deterministicCleanup
	candidateArtist  string              // artist the search result showed, before provider info replaces it
	publicLyricProof *providerLyricProof // set only from the successful yt-dlp info file
	shared           catalog.Download    // managed by the shared sweeper, never a private discard
	pendingImport    bool                // publish this first write with its track
	importUpload     uuid.UUID           // provider upload for job replay, not playback authority
}

func (p *Processor) downloadAndStore(ctx context.Context, job *download.DownloadJob) (*TrackMetadata, error) {
	return p.acquire(ctx, job, 0)
}

func downloadMetadata(job *download.DownloadJob) *TrackMetadata {
	if job.Recording != nil {
		// The catalog's facts belong to this listener's copy, not to the upload.
		// Mixed in here they would become evidence on the shared track.
		upload := *job
		upload.Title, upload.Artist, upload.Album = "", "", ""
		job = &upload
	}
	metadata := &TrackMetadata{
		Title:      firstNonEmpty(job.Title, job.URL),
		Artist:     firstNonEmpty(job.Artist, job.Uploader),
		Album:      job.Album,
		Uploader:   job.Uploader,
		DurationMs: job.DurationMs,
		SourceURL:  job.URL,
		SourceType: job.SourceType,

		candidateArtist: job.Artist,
		Raw: map[string]interface{}{
			"candidate_id":   job.CandidateID,
			"source_id":      job.SourceID,
			"title":          job.Title,
			"artist":         job.Artist,
			"album":          job.Album,
			"uploader":       job.Uploader,
			"duration_ms":    job.DurationMs,
			"source_url":     job.URL,
			"source_type":    job.SourceType,
			"thumbnail_url":  job.ThumbnailURL,
			"source_quality": job.Metadata["sourceQuality"],
		},
	}
	if job.MBRecordingID != nil {
		metadata.PreselectedMBID = *job.MBRecordingID
	}
	return metadata
}

func (p *Processor) transfer(ctx context.Context, job *download.DownloadJob, metadata *TrackMetadata, claim *downloadClaim) (*TrackMetadata, error) {
	tmpPath, contentType, err := p.obtainAudioFile(ctx, job, metadata, claim)
	if err != nil {
		return nil, err
	}
	defer os.Remove(tmpPath)

	file, err := os.Open(tmpPath)
	if err != nil {
		return nil, fmt.Errorf("open downloaded audio: %w", err)
	}
	defer file.Close()

	if contentType == "" {
		contentType = mime.TypeByExtension(filepath.Ext(tmpPath))
	}
	if contentType == "" {
		contentType = "application/octet-stream"
	}
	quality, err := probeAudioFile(ctx, tmpPath, contentType)
	if err != nil {
		return nil, fmt.Errorf("probe downloaded audio: %w", err)
	}
	// A job (including its retry count) can be replayed after SQL success.
	// Never address an upload by job ID. Capture the digest of the same
	// local spool before the one create-only Put and before publishing it.
	key := storage.NewDownloadSourceKey(filepath.Ext(tmpPath))
	sourceFileHash, size, err := hashFileSHA256(file)
	if err != nil {
		return nil, fmt.Errorf("hash downloaded audio: %w", err)
	}
	var d catalog.Download
	if claim != nil {
		d, err = claim.inspect(file, metadata, quality, sourceFileHash, size)
		if err != nil {
			return nil, err
		}
		if d.Key != "" {
			if claim.requiredMS == 0 {
				err = p.trackRepo.BeginImportPut(ctx, d)
			} else {
				err = p.trackRepo.BeginDownloadPut(ctx, d)
			}
			if err != nil {
				return nil, err
			}
			key = d.Key
			claim.attempted = true
		}
	}
	if err := p.storage.PutDownloadObject(ctx, key, file, size, quality.ContentType); err != nil {
		return nil, fmt.Errorf("upload audio to object storage: %w", err)
	}
	if d.Key != "" {
		claim.acknowledged = true
		if err := d.Verify(ctx, p.storage); err != nil {
			return nil, err
		}
		if claim.requiredMS == 0 {
			metadata.pendingImport = true
		} else if err := p.trackRepo.CompleteDownload(ctx, d); err != nil {
			return nil, fmt.Errorf("publish full download: %w", err)
		}
		metadata.shared = d
	}
	metadata.StorageKey = key
	metadata.SourceFileHash = sourceFileHash
	metadata.FileSizeBytes = size
	metadata.AudioQuality = quality
	return metadata, nil
}

// AudioQuality contains immutable facts reported by ffprobe for one stored artifact.
type AudioQuality struct {
	Codec            string `json:"codec"`
	BitrateKbps      int    `json:"bitrateKbps"`
	SampleRateHz     int    `json:"sampleRateHz"`
	Channels         int    `json:"channels"`
	ContentType      string `json:"contentType"`
	streamDurationMS int    // independent ffprobe evidence for newly stored lyrics, not a catalog field
}

type ffprobeOutput struct {
	Streams []struct {
		CodecName  string `json:"codec_name"`
		BitRate    string `json:"bit_rate"`
		SampleRate string `json:"sample_rate"`
		Channels   int    `json:"channels"`
		Duration   string `json:"duration"`
	} `json:"streams"`
	Format struct {
		BitRate    string `json:"bit_rate"`
		FormatName string `json:"format_name"`
	} `json:"format"`
}

func probeAudioFile(ctx context.Context, path, fallbackContentType string) (AudioQuality, error) {
	probeCtx, cancel := context.WithTimeout(ctx, audioQualityProbeTimeout)
	defer cancel()

	cmd := exec.CommandContext(probeCtx, "ffprobe",
		"-v", "error",
		"-select_streams", "a:0",
		"-show_entries", "stream=codec_name,bit_rate,sample_rate,channels,duration:format=bit_rate,format_name",
		"-of", "json",
		path,
	)
	stdout := limitedOutput{limit: maxYTDLPLogBytes}
	stderr := limitedOutput{limit: maxYTDLPLogBytes}
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		if probeCtx.Err() != nil {
			return AudioQuality{}, fmt.Errorf("ffprobe timed out or canceled: %w", probeCtx.Err())
		}
		return AudioQuality{}, fmt.Errorf("ffprobe failed: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
	var probed ffprobeOutput
	if err := json.Unmarshal([]byte(stdout.String()), &probed); err != nil {
		return AudioQuality{}, fmt.Errorf("decode ffprobe output: %w", err)
	}
	if len(probed.Streams) == 0 {
		return AudioQuality{}, errors.New("ffprobe found no audio stream")
	}
	stream := probed.Streams[0]
	sampleRate, _ := strconv.Atoi(stream.SampleRate)
	bitRate, _ := strconv.ParseInt(stream.BitRate, 10, 64)
	if bitRate <= 0 {
		bitRate, _ = strconv.ParseInt(probed.Format.BitRate, 10, 64)
	}
	quality := AudioQuality{
		Codec:        stream.CodecName,
		BitrateKbps:  int((bitRate + 500) / 1000),
		SampleRateHz: sampleRate,
		Channels:     stream.Channels,
		ContentType:  audioContentType(stream.CodecName, probed.Format.FormatName, fallbackContentType),
	}
	if seconds, err := strconv.ParseFloat(stream.Duration, 64); err == nil && seconds >= 1 && seconds <= 3600 {
		quality.streamDurationMS = int(seconds*1000 + 0.5)
	}
	if quality.Codec == "" || quality.BitrateKbps <= 0 || quality.SampleRateHz <= 0 || quality.Channels <= 0 {
		return AudioQuality{}, fmt.Errorf("ffprobe returned incomplete audio stream facts")
	}
	return quality, nil
}

func audioContentType(codec, formatName, fallback string) string {
	switch strings.ToLower(codec) {
	case "mp3":
		return "audio/mpeg"
	case "aac":
		format := strings.ToLower(formatName)
		if strings.Contains(format, "mp4") || strings.Contains(format, "mov") {
			return "audio/mp4"
		}
		return "audio/aac"
	case "flac":
		return "audio/flac"
	case "opus":
		return "audio/opus"
	case "vorbis":
		return "audio/ogg"
	case "pcm_s16le", "pcm_s24le", "pcm_s32le", "pcm_f32le", "pcm_f64le":
		return "audio/wav"
	}
	if strings.Contains(strings.ToLower(formatName), "wav") {
		return "audio/wav"
	}
	if fallback != "" && fallback != "application/octet-stream" {
		return fallback
	}
	return "application/octet-stream"
}

func (p *Processor) obtainAudioFile(ctx context.Context, job *download.DownloadJob, metadata *TrackMetadata, claim *downloadClaim) (string, string, error) {
	if strings.HasPrefix(job.URL, "fixture://") || job.SourceType == "fixture" {
		return writeFixtureWAV()
	}
	if strings.HasPrefix(job.URL, "file://") {
		path := strings.TrimPrefix(job.URL, "file://")
		if path == "" {
			return "", "", fmt.Errorf("empty file URL")
		}
		return copyToBoundedTemp(path, 256*1024*1024)
	}
	return runYTDLPTransfer(ctx, "yt-dlp", job.URL, metadata, maxYTDLPOutputBytes, claim)
}

func writeFixtureWAV() (path, contentType string, err error) {
	file, err := os.CreateTemp("", "omp-fixture-*.wav")
	if err != nil {
		return "", "", err
	}
	defer func() {
		if closeErr := file.Close(); err == nil && closeErr != nil {
			path, contentType, err = "", "", closeErr
		}
		if err != nil {
			_ = os.Remove(file.Name())
		}
	}()

	const sampleRate = 8000
	const seconds = 1
	const dataSize = sampleRate * seconds * 2
	if _, err := file.Write([]byte("RIFF")); err != nil {
		return "", "", err
	}
	if err := binary.Write(file, binary.LittleEndian, uint32(36+dataSize)); err != nil {
		return "", "", err
	}
	if _, err := file.Write([]byte("WAVEfmt ")); err != nil {
		return "", "", err
	}
	if err := binary.Write(file, binary.LittleEndian, uint32(16)); err != nil {
		return "", "", err
	}
	if err := binary.Write(file, binary.LittleEndian, uint16(1)); err != nil {
		return "", "", err
	}
	if err := binary.Write(file, binary.LittleEndian, uint16(1)); err != nil {
		return "", "", err
	}
	if err := binary.Write(file, binary.LittleEndian, uint32(sampleRate)); err != nil {
		return "", "", err
	}
	if err := binary.Write(file, binary.LittleEndian, uint32(sampleRate*2)); err != nil {
		return "", "", err
	}
	if err := binary.Write(file, binary.LittleEndian, uint16(2)); err != nil {
		return "", "", err
	}
	if err := binary.Write(file, binary.LittleEndian, uint16(16)); err != nil {
		return "", "", err
	}
	if _, err := file.Write([]byte("data")); err != nil {
		return "", "", err
	}
	if err := binary.Write(file, binary.LittleEndian, uint32(dataSize)); err != nil {
		return "", "", err
	}
	for i := 0; i < sampleRate*seconds; i++ {
		if err := binary.Write(file, binary.LittleEndian, int16(0)); err != nil {
			return "", "", err
		}
	}
	return file.Name(), "audio/wav", nil
}

func copyToBoundedTemp(source string, maxBytes int64) (string, string, error) {
	in, err := os.Open(source)
	if err != nil {
		return "", "", err
	}
	defer in.Close()
	info, err := in.Stat()
	if err != nil {
		return "", "", err
	}
	if info.Size() > maxBytes {
		return "", "", fmt.Errorf("downloaded file too large: %d bytes", info.Size())
	}
	out, err := os.CreateTemp("", "omp-download-*"+filepath.Ext(source))
	if err != nil {
		return "", "", err
	}
	outPath := out.Name()
	defer out.Close()
	if _, err := io.Copy(out, in); err != nil {
		os.Remove(outPath)
		return "", "", err
	}
	return outPath, mime.TypeByExtension(filepath.Ext(source)), nil
}

func runYTDLPCommand(ctx context.Context, executable, sourceURL string, metadata *TrackMetadata, maxBytes int64) (string, string, error) {
	return runYTDLPTransfer(ctx, executable, sourceURL, metadata, maxBytes, nil)
}

func runYTDLPTransfer(ctx context.Context, executable, sourceURL string, metadata *TrackMetadata, maxBytes int64, claim *downloadClaim) (string, string, error) {
	if _, err := exec.LookPath(executable); err != nil {
		return "", "", fmt.Errorf("yt-dlp is not installed")
	}
	dir, err := os.MkdirTemp("", "omp-ytdlp-*")
	if err != nil {
		return "", "", err
	}
	defer os.RemoveAll(dir)

	outputTemplate := filepath.Join(dir, "audio.%(ext)s")
	// Durable imports prefer the best audio-only rendition, falling back to
	// the same source's muxed audio when necessary. Keep the existing MP3
	// contract, but don't use the extractor's medium-quality encoding default.
	args := []string{
		"--no-playlist", "--max-filesize", fmt.Sprintf("%d", maxBytes),
		"--format", "bestaudio/best", "--extract-audio", "--audio-format", "mp3", "--audio-quality", "0", "--keep-video",
		"--write-info-json", "--no-progress", "-o", outputTemplate,
	}
	if claim != nil {
		if err := claim.source.Run(ctx, dir, args); err != nil {
			return "", "", err
		}
		return collectYTDLPOutput(ctx, dir, metadata, maxBytes)
	}
	cmd := exec.CommandContext(ctx, executable, append(args, sourceURL)...)
	var output limitedOutput
	output.limit = maxYTDLPLogBytes
	cmd.Stdout = &output
	cmd.Stderr = &output
	if err := cmd.Run(); err != nil {
		if download.SaysProtected(output.String()) {
			return "", "", download.ErrProtectedSource
		}
		return "", "", fmt.Errorf("yt-dlp failed: %w: %s", err, strings.TrimSpace(output.String()))
	}
	return collectYTDLPOutput(ctx, dir, metadata, maxBytes)
}

func collectYTDLPOutput(ctx context.Context, dir string, metadata *TrackMetadata, maxBytes int64) (string, string, error) {
	audioPath := filepath.Join(dir, "audio.mp3")
	info, err := os.Lstat(audioPath)
	if errors.Is(err, os.ErrNotExist) || (err == nil && !info.Mode().IsRegular()) {
		return "", "", fmt.Errorf("yt-dlp did not produce an audio file")
	}
	if err != nil {
		return "", "", err
	}
	if info.Size() > maxBytes {
		if err := retryBoundedYTDLPEncode(ctx, dir, audioPath, info.Size(), maxBytes); err != nil {
			return "", "", err
		}
	}
	path, _, err := copyToBoundedTemp(audioPath, maxBytes)
	if err != nil {
		return "", "", err
	}
	populateMetadataFromInfo(filepath.Join(dir, "audio.info.json"), metadata)
	metadata.importUpload = metadata.importIdentity()
	// The encoder output is explicitly MP3, including in images without mime.types.
	return path, "audio/mpeg", nil
}

// Yt-dlp's size limit applies to the rendition, not the resulting MP3. If
// premium encoding crosses the cap, use its retained input at the previous
// encoder quality. Never re-fetch, change renditions, or truncate the audio.
func retryBoundedYTDLPEncode(ctx context.Context, dir, audioPath string, encodedBytes, maxBytes int64) error {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	var input string
	for _, entry := range entries {
		name := entry.Name()
		if !entry.Type().IsRegular() || !strings.HasPrefix(name, "audio.") || name == "audio.mp3" || name == "audio.info.json" {
			continue
		}
		if input != "" {
			return fmt.Errorf("downloaded file too large: %d bytes (ambiguous retained rendition)", encodedBytes)
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if info.Size() > maxBytes {
			return fmt.Errorf("downloaded file too large: %d bytes (retained rendition exceeds cap)", encodedBytes)
		}
		input = filepath.Join(dir, name)
	}
	if input == "" {
		return fmt.Errorf("downloaded file too large: %d bytes", encodedBytes)
	}
	if err := os.Remove(audioPath); err != nil {
		return err
	}
	cmd := exec.CommandContext(ctx, "ffmpeg", "-nostdin", "-v", "error", "-n", "-protocol_whitelist", "file",
		"-format_whitelist", "aac,asf,avi,flac,flv,matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,mp3,mpegts,ogg,wav",
		"-i", input, "-vn", "-c:a", "libmp3lame", "-q:a", "5", audioPath)
	output := limitedOutput{limit: maxYTDLPLogBytes}
	cmd.Stderr = &output
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("encode retained rendition under audio size cap: %w: %s", err, strings.TrimSpace(output.String()))
	}
	return nil
}

type limitedOutput struct {
	buf       strings.Builder
	limit     int
	truncated bool
}

func (o *limitedOutput) Write(p []byte) (int, error) {
	if o.limit <= 0 || o.buf.Len() >= o.limit {
		o.truncated = true
		return len(p), nil
	}
	remaining := o.limit - o.buf.Len()
	if len(p) > remaining {
		o.buf.Write(p[:remaining])
		o.truncated = true
		return len(p), nil
	}
	o.buf.Write(p)
	return len(p), nil
}

func (o *limitedOutput) String() string {
	if o.truncated {
		return o.buf.String() + "... (yt-dlp output truncated)"
	}
	return o.buf.String()
}

func populateMetadataFromInfo(path string, metadata *TrackMetadata) {
	data, err := os.ReadFile(path)
	if err != nil {
		return
	}
	var raw map[string]interface{}
	if err := json.Unmarshal(data, &raw); err != nil {
		return
	}
	applyProviderInfo(metadata, raw)
}

func applyProviderInfo(metadata *TrackMetadata, raw map[string]any) {
	metadata.Raw = raw
	metadata.publicLyricProof = capturePublicLyricProof(metadata.SourceURL, metadata.SourceType, raw)
	metadata.Title = firstNonEmpty(stringValue(raw, "title"), metadata.Title)
	metadata.Artist = firstNonEmpty(stringValue(raw, "artist"), stringValue(raw, "uploader"), metadata.Artist)
	metadata.Uploader = firstNonEmpty(stringValue(raw, "uploader"), metadata.Uploader)
	if duration := int(floatValue(raw, "duration") * 1000); duration > 0 {
		metadata.DurationMs = duration
	}
}

type deterministicCleanup struct {
	RawTitle    string  `json:"raw_title,omitempty"`
	RawArtist   string  `json:"raw_artist,omitempty"`
	Title       string  `json:"title,omitempty"`
	Artist      string  `json:"artist,omitempty"`
	Version     string  `json:"version,omitempty"`
	RemixArtist string  `json:"remix_artist,omitempty"`
	Method      string  `json:"method,omitempty"`
	Applied     bool    `json:"applied"`
	Confidence  float64 `json:"confidence,omitempty"`
}

func applyDeterministicCleanup(metadata *TrackMetadata) deterministicCleanup {
	cleanup := deterministicCleanup{
		RawTitle:  metadata.Title,
		RawArtist: metadata.Artist,
	}
	parsed := matcher.ParseTitle(metadata.Title, metadata.candidateArtist, metadata.Artist, metadata.Uploader)
	cleanup.Method = parsed.Method
	cleanup.Title = firstNonEmpty(parsed.DisplayTrack, parsed.Track)
	cleanup.Artist = parsed.Artist
	cleanup.RemixArtist = parsed.RemixArtist
	cleanup.Version = parsed.Version
	metadata.Version = parsed.Version
	metadata.RemixArtist = parsed.RemixArtist

	if parsed.Method != "separator" || parsed.Artist == "" || parsed.Track == "" {
		return cleanup
	}

	metadata.Title = firstNonEmpty(parsed.DisplayTrack, parsed.Track)
	metadata.Artist = parsed.Artist
	cleanup.Applied = true
	cleanup.Confidence = 0.65
	return cleanup
}

func providerMetadata(metadata *TrackMetadata) map[string]interface{} {
	provider := make(map[string]interface{})
	keys := []string{"id", "title", "fulltitle", "artist", "album", "uploader", "channel", "duration", "duration_ms", "webpage_url", "source_url", "source_type", "thumbnail", "thumbnail_url", "candidate_id", "source_id", "source_quality"}
	for _, key := range keys {
		if value, ok := metadata.Raw[key]; ok && providerValueIsPresent(value) {
			provider[key] = value
		}
	}
	if _, ok := provider["title"]; !ok && metadata.Title != "" {
		provider["title"] = metadata.Title
	}
	if _, ok := provider["artist"]; !ok && metadata.Artist != "" {
		provider["artist"] = metadata.Artist
	}
	if metadata.Album != "" {
		provider["album"] = metadata.Album
	}
	if metadata.Uploader != "" {
		provider["uploader"] = metadata.Uploader
	}
	if metadata.DurationMs > 0 {
		provider["duration_ms"] = metadata.DurationMs
	}
	if metadata.SourceURL != "" {
		provider["source_url"] = metadata.SourceURL
	}
	if metadata.SourceType != "" {
		provider["source_type"] = metadata.SourceType
	}
	return provider
}

func providerValueIsPresent(value interface{}) bool {
	if value == nil {
		return false
	}
	if s, ok := value.(string); ok {
		return s != ""
	}
	return true
}

func metadataProvenance(metadata *TrackMetadata, cleanup deterministicCleanup) json.RawMessage {
	payload := map[string]interface{}{
		"raw_provider":  providerMetadata(metadata),
		"deterministic": cleanup,
	}
	encoded, _ := json.Marshal(payload)
	return encoded
}

// hashFileSHA256 measures a bounded spool and rewinds the same handle for Put.
// The prefix matches what the stems worker reports for the object it downloads,
// which is what makes the two hashes comparable.
func hashFileSHA256(file *os.File) (string, int64, error) {
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return "", 0, err
	}
	digest := sha256.New()
	size, err := io.Copy(digest, io.LimitReader(file, maxYTDLPOutputBytes+1))
	if err != nil {
		return "", 0, err
	}
	if size <= 0 || size > maxYTDLPOutputBytes {
		return "", 0, fmt.Errorf("downloaded audio size is out of bounds")
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return "", 0, err
	}
	return "sha256:" + hex.EncodeToString(digest.Sum(nil)), size, nil
}

// createTrack creates or retrieves the track record
func (p *Processor) createTrack(ctx context.Context, job *download.DownloadJob, metadata *TrackMetadata) (*db.Track, bool, error) {
	cleanup := applyDeterministicCleanup(metadata)
	metadata.Cleanup = cleanup
	provenance := metadataProvenance(metadata, cleanup)
	if recording := job.Recording; recording != nil && recording.Verifies(metadata.measuredMs()) {
		return p.createVerifiedTrack(ctx, job, metadata, *recording)
	}
	status := "provider"
	var confidence *float64
	if cleanup.Applied {
		status = "cleaned"
		confidence = &cleanup.Confidence
	}
	opts := append(p.storedAudio(job, metadata),
		db.WithMetadata(provenance),
		db.WithMetadataEnrichment(status, confidence, provenance, ""),
		db.WithVersion(metadata.Version),
	)
	if metadata.PreselectedMBID != "" {
		mbid, err := uuid.Parse(metadata.PreselectedMBID)
		if err == nil {
			opts = append(opts, db.WithMusicBrainzIDs(&mbid, nil, nil))
		}
	}

	return p.trackRepo.CreateTrackFromMetadata(ctx, metadata.Artist, metadata.Title, metadata.Album, metadata.DurationMs, opts...)
}

// createVerifiedTrack names a new shared track after the recording the server's
// own matcher accepted and the transferred audio confirmed. A track that already
// exists is returned as it is: other accounts may have it.
func (p *Processor) createVerifiedTrack(ctx context.Context, job *download.DownloadJob, metadata *TrackMetadata, recording download.Recording) (*db.Track, bool, error) {
	id := func(raw string) *uuid.UUID {
		if value, err := uuid.Parse(raw); err == nil {
			return &value
		}
		return nil
	}
	provenance, err := json.Marshal(map[string]any{
		"raw_provider": providerMetadata(metadata), "deterministic": metadata.Cleanup, "recording": recording,
	})
	if err != nil {
		return nil, false, fmt.Errorf("encode track provenance: %w", err)
	}
	opts := append(p.storedAudio(job, metadata),
		db.WithMetadata(provenance),
		db.WithMetadataEnrichment("enriched", nil, provenance, recording.CoverArtURL),
		db.WithMusicBrainzIDs(id(recording.MBID), id(recording.EditionMBID), id(recording.ArtistMBID)),
	)
	return p.trackRepo.CreateTrackFromMetadata(ctx, recording.Artist, recording.Title, recording.Album, metadata.DurationMs, opts...)
}

// measuredMs is the length of the transferred audio, or what the provider said
// when the file does not carry one.
func (m *TrackMetadata) measuredMs() int {
	if m.AudioQuality.streamDurationMS > 0 {
		return m.AudioQuality.streamDurationMS
	}
	return m.DurationMs
}

// storedAudio describes the stored file and where it came from.
func (p *Processor) storedAudio(job *download.DownloadJob, metadata *TrackMetadata) []db.TrackOption {
	opts := []db.TrackOption{
		db.WithSource(metadata.SourceURL, metadata.SourceType),
		db.WithDownloadStorage(metadata.StorageKey, metadata.SourceFileHash, metadata.FileSizeBytes),
		db.WithAudioQuality(
			metadata.AudioQuality.Codec,
			metadata.AudioQuality.BitrateKbps,
			metadata.AudioQuality.SampleRateHz,
			metadata.AudioQuality.Channels,
			metadata.AudioQuality.ContentType,
		),
	}
	if metadata.pendingImport {
		opts = append(opts, db.WithPendingImport(metadata.shared))
	} else if metadata.shared.Key != "" {
		opts = append(opts, db.WithSharedDownload())
	}
	if metadata.importUpload != uuid.Nil {
		opts = append(opts, db.WithDownloadImport(metadata.importUpload, job))
	}
	if evidence, ok := metadata.committedLyricEvidence(); ok {
		opts = append(opts, db.WithPublicYouTubeLyricSource(evidence))
	}
	return opts
}

// AudioQualityRepairResult reports one idempotent stored-artifact probe.
type AudioQualityRepairResult struct {
	Status  string       `json:"status"`
	Quality AudioQuality `json:"quality,omitempty"`
}

// RepairAudioQuality backfills immutable artifact facts without changing the artifact.
// A complete track is skipped, making repeated bounded maintenance passes idempotent.
func (p *Processor) RepairAudioQuality(ctx context.Context, track *db.Track) (AudioQualityRepairResult, error) {
	repairCtx, cancel := context.WithTimeout(ctx, audioQualityRepairTimeout)
	defer cancel()

	if track == nil {
		return AudioQualityRepairResult{}, errors.New("track is required")
	}
	if hasCompleteAudioQuality(track) {
		return AudioQualityRepairResult{Status: "skipped"}, nil
	}
	if p.storage == nil {
		return AudioQualityRepairResult{}, errors.New("object storage is not configured")
	}
	storageKey := strings.TrimSpace(track.StorageKey.String)
	if !track.StorageKey.Valid || storageKey == "" {
		return AudioQualityRepairResult{}, errors.New("track has no stored audio object")
	}
	if err := p.trackRepo.MarkAudioQualityProbeAttempt(repairCtx, track.ID); err != nil {
		return AudioQualityRepairResult{}, fmt.Errorf("record audio quality probe attempt: %w", err)
	}

	reader, info, err := p.storage.GetObject(repairCtx, storageKey)
	if err != nil {
		return AudioQualityRepairResult{}, fmt.Errorf("get stored audio object: %w", err)
	}
	defer reader.Close()
	if info != nil && info.Size > maxYTDLPOutputBytes {
		return AudioQualityRepairResult{}, fmt.Errorf("stored audio object too large: %d bytes", info.Size)
	}

	ext := filepath.Ext(storageKey)
	tmp, err := os.CreateTemp("", "omp-quality-backfill-*"+ext)
	if err != nil {
		return AudioQualityRepairResult{}, err
	}
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)
	written, copyErr := io.Copy(tmp, io.LimitReader(reader, maxYTDLPOutputBytes+1))
	closeErr := tmp.Close()
	if copyErr != nil {
		return AudioQualityRepairResult{}, fmt.Errorf("copy stored audio object: %w", copyErr)
	}
	if closeErr != nil {
		return AudioQualityRepairResult{}, fmt.Errorf("close stored audio object: %w", closeErr)
	}
	if written > maxYTDLPOutputBytes {
		return AudioQualityRepairResult{}, fmt.Errorf("stored audio object exceeds %d bytes", maxYTDLPOutputBytes)
	}

	contentType := ""
	if info != nil {
		contentType = info.ContentType
	}
	quality, err := probeAudioFile(repairCtx, tmpPath, contentType)
	if err != nil {
		return AudioQualityRepairResult{}, err
	}
	if err := p.trackRepo.UpdateAudioQuality(
		repairCtx,
		track.ID,
		quality.Codec,
		quality.BitrateKbps,
		quality.SampleRateHz,
		quality.Channels,
		quality.ContentType,
	); err != nil {
		return AudioQualityRepairResult{}, err
	}
	return AudioQualityRepairResult{Status: "processed", Quality: quality}, nil
}

func hasCompleteAudioQuality(track *db.Track) bool {
	return track.Codec.Valid && strings.TrimSpace(track.Codec.String) != "" &&
		track.BitrateKbps.Valid && track.BitrateKbps.Int32 > 0 &&
		track.SampleRateHz.Valid && track.SampleRateHz.Int32 > 0 &&
		track.Channels.Valid && track.Channels.Int32 > 0 &&
		track.ContentType.Valid && strings.TrimSpace(track.ContentType.String) != ""
}

// runMatching runs MusicBrainz matching and stores suggestions
func (p *Processor) runMatching(ctx context.Context, track *db.Track, metadata *TrackMetadata) error {
	if track.MBVerified || track.MetadataUserEdited || metadata.PreselectedMBID != "" || p.matcher == nil {
		return nil
	}
	provider := providerMetadata(metadata)
	matchMetadata := matcher.TrackMetadata{
		Title:         metadata.Title,
		Artist:        metadata.Artist,
		Album:         metadata.Album,
		Uploader:      metadata.Uploader,
		SourceType:    metadata.SourceType,
		SourceDomain:  sourceDomain(metadata.SourceURL),
		ThumbnailURL:  stringValueFromMap(provider, "thumbnail_url"),
		RawProvider:   provider,
		Deterministic: deterministicCleanupMetadata(metadata.Cleanup),
	}
	if metadata.DurationMs > 0 {
		matchMetadata.DurationMs = metadata.DurationMs
	}
	if p.matcher.MatchNonMusic(matchMetadata) {
		log.Printf("Track %d appears to be non-music content, skipping matching", track.ID)
		return nil
	}
	output, err := p.matcher.Match(ctx, matchMetadata)
	if err != nil {
		_ = p.trackRepo.UpdateMBMatch(ctx, track.ID, failedMBMatchUpdate(err))
		return fmt.Errorf("matching failed: %w", err)
	}
	blockAutomaticMBIdentityForProviderDesignation(output, provider)
	update := automaticMBMatchUpdate(output)
	return p.trackRepo.UpdateMBMatch(ctx, track.ID, update)
}

func blockAutomaticMBIdentityForProviderDesignation(output *matcher.MatchOutput, provider map[string]interface{}) {
	if output == nil || !output.Verified || output.BestMatch == nil {
		return
	}
	var blockedReasons []string
	if output.BestMatch.Score != nil && output.BestMatch.Score.MissingCandidateDuration {
		blockedReasons = append(blockedReasons, "musicbrainz_duration_missing")
	}
	for _, sourceTitle := range rawProviderTitleSurfaces(provider) {
		if !hasIdentityDesignation(sourceTitle) {
			continue
		}
		parsedSource := matcher.ParseTitle(sourceTitle)
		candidateMatches := hasIdentityDesignation(output.BestMatch.Title)
		if parsedSource.IsRemix {
			candidateMatches = matcher.HasMatchingRemixDesignation(parsedSource, output.BestMatch.Title)
		}
		if !candidateMatches {
			blockedReasons = append(blockedReasons, "provider_designation_missing_from_musicbrainz_title")
			break
		}
	}
	if len(blockedReasons) == 0 {
		return
	}
	output.Verified = false
	output.AutoMatchBlockedReason = strings.Join(blockedReasons, ",")
	output.Suggestions = prependSuggestion(*output.BestMatch, output.Suggestions)
}

func rawProviderTitleSurfaces(provider map[string]interface{}) []string {
	titles := make([]string, 0, 2)
	for _, key := range []string{"title", "fulltitle"} {
		title := stringValueFromMap(provider, key)
		if title == "" {
			continue
		}
		duplicate := false
		for _, existing := range titles {
			if title == existing {
				duplicate = true
				break
			}
		}
		if !duplicate {
			titles = append(titles, title)
		}
	}
	return titles
}

func hasIdentityDesignation(title string) bool {
	return identityDesignationPattern.MatchString(title)
}

func prependSuggestion(best matcher.MatchResult, suggestions []matcher.MatchResult) []matcher.MatchResult {
	result := []matcher.MatchResult{best}
	for _, suggestion := range suggestions {
		if suggestion.MBID != best.MBID {
			result = append(result, suggestion)
		}
	}
	if len(result) > 3 {
		return result[:3]
	}
	return result
}

func failedMBMatchUpdate(matchErr error) *db.MBMatchUpdate {
	failedProvenance, _ := json.Marshal(map[string]interface{}{
		"musicbrainz": map[string]interface{}{
			"status": "failed",
			"error":  matchErr.Error(),
		},
	})
	return &db.MBMatchUpdate{
		RespectUserEdits:        true,
		MetadataStatus:          "failed",
		ClearMetadataConfidence: true,
		MetadataProvenance:      failedProvenance,
	}
}

func automaticMBMatchUpdate(output *matcher.MatchOutput) *db.MBMatchUpdate {
	update := &db.MBMatchUpdate{RespectUserEdits: true}
	if output.BestMatch != nil {
		confidence := output.BestMatch.Confidence
		update.MetadataConfidence = &confidence
		if output.Verified {
			verified := true
			update.MBVerified = &verified
			update.ApplyMBIdentity = true
			if output.BestMatch.MBID != "" {
				if mbid, err := uuid.Parse(output.BestMatch.MBID); err == nil {
					update.MBRecordingID = &mbid
				}
			}
			if output.BestMatch.ArtistMBID != "" {
				if mbid, err := uuid.Parse(output.BestMatch.ArtistMBID); err == nil {
					update.MBArtistID = &mbid
				}
			}
			if output.BestMatch.ReleaseID != "" {
				if mbid, err := uuid.Parse(output.BestMatch.ReleaseID); err == nil {
					update.MBReleaseID = &mbid
				}
			}
			update.MetadataStatus = "enriched"
			update.Title = output.BestMatch.Title
			update.Artist = output.BestMatch.Artist
			update.Album = output.BestMatch.Album
			update.DurationMs = output.BestMatch.Duration
			update.CoverArtURL = output.BestMatch.CoverArtURL
		} else {
			update.MetadataStatus = "suggested"
		}
	} else {
		update.MetadataStatus = "no_match"
		update.ClearMetadataConfidence = true
	}
	mbProvenance, _ := json.Marshal(map[string]interface{}{
		"musicbrainz": map[string]interface{}{
			"status":                    update.MetadataStatus,
			"verified":                  output.Verified,
			"best_match":                output.BestMatch,
			"suggestions":               output.Suggestions,
			"parsed_title":              output.ParsedTitle,
			"auto_match_blocked_reason": output.AutoMatchBlockedReason,
			"ollama":                    output.Disambiguation,
		},
	})
	update.MetadataProvenance = mbProvenance
	if !output.Verified && len(output.Suggestions) > 0 {
		suggestions := matcher.BuildSuggestionsJSON(output.Suggestions)
		if suggestionsJSON, err := json.Marshal(suggestions); err == nil {
			update.MetadataJSON = suggestionsJSON
		}
	}
	return update
}

// addToLibrary adds the track to the user's library, named first if they added
// it as a catalog song, so it never appears under the upload's title.
func (p *Processor) addToLibrary(ctx context.Context, job *download.DownloadJob, trackID int64) error {
	if p.libraryRepo == nil {
		return nil
	}
	userUUID, err := uuid.Parse(job.UserID)
	if err != nil {
		return fmt.Errorf("invalid user ID: %w", err)
	}
	if job.Recording != nil {
		if err := p.libraryRepo.SetTrackRecording(ctx, userUUID, trackID, *job.Recording); err != nil {
			return err
		}
	}
	_, err = p.libraryRepo.AddTrackToLibrary(ctx, userUUID, trackID)
	if err != nil {
		if err == db.ErrTrackAlreadyInLibrary {
			return nil
		}
		return err
	}
	return nil
}

func (p *Processor) recordTrackSource(ctx context.Context, job *download.DownloadJob, trackID int64) {
	if p.sourceRepo == nil || job == nil {
		return
	}
	if err := p.sourceRepo.UpsertTrackSource(ctx, trackID, job.SourceType, job.SourceID, job.URL); err != nil {
		log.Printf("Warning: failed to record track source for track %d: %v", trackID, err)
	}
}

// attachTrackToPlaylistIntent routes a finished download to whichever playlist
// intent it carries. A playlist import and a single "add this to that playlist"
// pick are different intents that happen to share the job fields: the import
// owns item state and job counts, the pick only owns membership. Keeping them
// in separate functions is what stops one from quietly acquiring the other's
// bookkeeping.
func (p *Processor) attachTrackToPlaylistIntent(ctx context.Context, job *download.DownloadJob, trackID int64) error {
	if job == nil {
		return nil
	}
	if job.PlaylistImportItemID != 0 {
		return p.attachPlaylistImportTrack(ctx, job, trackID)
	}
	return p.attachTargetPlaylistTrack(ctx, job, trackID)
}

// attachTargetPlaylistTrack honors a playlist the user chose when the download
// was queued. Ownership was settled at enqueue time; this runs with no request
// context, so it deliberately does not re-authorize and must not invent one.
func (p *Processor) attachTargetPlaylistTrack(ctx context.Context, job *download.DownloadJob, trackID int64) error {
	if p.playlistRepo == nil || job.PlaylistID == 0 {
		return nil
	}
	// Append, rather than AddTrackAtPosition with the job's PlaylistPosition.
	// A picked track has no source ordering to preserve, and PlaylistPosition
	// is 0 for this intent — which collides with whatever already sits at
	// position 0 and violates playlist_tracks_playlist_id_position_key. AddTracks
	// resolves the next free position in its own transaction.
	_, err := p.playlistRepo.AddTracks(ctx, job.PlaylistID, []int64{trackID})
	switch {
	case err == nil:
		// AddTracks reports an existing member as skipped rather than erroring,
		// so a retried job or a manual add that beat the download lands here and
		// is correctly not a failure.
		return nil
	case errors.Is(err, db.ErrPlaylistNotFound):
		// Downloads take minutes and the user may delete the playlist in the
		// meantime. The audio is still theirs and is already in their library;
		// failing or retrying the job over a vanished target would be wrong.
		log.Printf("Skipped playlist attach for track %d: playlist %d no longer exists", trackID, job.PlaylistID)
		return nil
	default:
		// A pick owns membership and nothing else. The audio downloaded and is
		// already in the library, so retrying the whole download over a failed
		// membership write would cost the user the track and tell them nothing.
		// Unlike an import, there is no per-item state left inconsistent.
		log.Printf("Warning: failed to add track %d to playlist %d: %v", trackID, job.PlaylistID, err)
		return nil
	}
}

func (p *Processor) attachPlaylistImportTrack(ctx context.Context, job *download.DownloadJob, trackID int64) error {
	if job == nil || job.PlaylistImportItemID == 0 {
		return nil
	}
	if p.importRepo != nil {
		return p.importRepo.CompletePlaylistImportItem(ctx, job.PlaylistImportItemID, trackID)
	}
	if p.playlistSourceRepo != nil {
		return p.playlistSourceRepo.CompletePlaylistImportItem(ctx, job.PlaylistImportItemID, trackID)
	}
	if p.playlistRepo != nil && job.PlaylistID != 0 {
		if err := p.playlistRepo.AddTrackAtPosition(ctx, job.PlaylistID, trackID, job.PlaylistPosition); err != nil && !errors.Is(err, db.ErrTrackAlreadyInPlaylist) {
			return err
		}
	}
	if p.importRepo != nil {
		if err := p.importRepo.MarkItemImported(ctx, job.PlaylistImportItemID, trackID); err != nil {
			return err
		}
		if job.PlaylistImportJobID != "" {
			if importJobID, err := uuid.Parse(job.PlaylistImportJobID); err == nil {
				if err := p.importRepo.RefreshJobCounts(ctx, importJobID); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

func (p *Processor) markPlaylistImportFailed(ctx context.Context, job *download.DownloadJob, jobErr error) {
	if p.importRepo == nil || job == nil || job.PlaylistImportItemID == 0 || jobErr == nil {
		return
	}
	if err := p.importRepo.MarkItemFailed(ctx, job.PlaylistImportItemID, jobErr.Error()); err != nil {
		log.Printf("Warning: failed to mark playlist import item %d failed: %v", job.PlaylistImportItemID, err)
	}
	if job.PlaylistImportJobID != "" {
		if importJobID, err := uuid.Parse(job.PlaylistImportJobID); err == nil {
			if err := p.importRepo.RefreshJobCounts(ctx, importJobID); err != nil {
				log.Printf("Warning: failed to refresh playlist import job %s counts: %v", job.PlaylistImportJobID, err)
			}
		}
	}
}

func (p *Processor) SetAnalyzerIdentity(analyzerName, analyzerVersion string) {
	if p == nil {
		return
	}
	p.analysisMu.Lock()
	defer p.analysisMu.Unlock()
	p.expectedAnalyzer = strings.TrimSpace(analyzerName)
	p.expectedAnalyzerVersion = strings.TrimSpace(analyzerVersion)
}

func (p *Processor) analyzerIdentity() (string, string) {
	p.analysisMu.Lock()
	defer p.analysisMu.Unlock()
	return p.expectedAnalyzer, p.expectedAnalyzerVersion
}

func (p *Processor) scheduleAnalysis(ctx context.Context, req analyzer.Request) error {
	p.analysisMu.Lock()
	if p.analysisQueue == nil || p.analysisStopping {
		p.analysisMu.Unlock()
		return fmt.Errorf("audio analysis queue is unavailable")
	}
	p.analysisTasks.Add(1)
	p.analysisNextTaskID++
	task := analysisTask{id: p.analysisNextTaskID, request: req}
	p.analysisOutstanding[task.id] = req
	queue := p.analysisQueue
	stop := p.analysisStop
	p.analysisMu.Unlock()
	select {
	case queue <- task:
		return nil
	case <-ctx.Done():
		p.finishAnalysisTask(task)
		return ctx.Err()
	case <-stop:
		p.finishAnalysisTask(task)
		return errors.New("audio analysis queue is shutting down")
	}
}

func (p *Processor) analysisWorker() {
	for {
		select {
		case task := <-p.analysisQueue:
			if p.analysisCtx.Err() == nil {
				if task.privateSource != nil {
					p.runPrivateImportAnalysis(task)
				} else {
					p.runAnalysis(task.request)
				}
			}
			p.finishAnalysisTask(task)
		case <-p.analysisCtx.Done():
			return
		}
	}
}

// Shutdown stops submissions and drains cooperative work until the caller's
// recovery reserve. Outstanding rows then use an independent bounded recovery
// context while the database is still open. A client that ignores cancellation
// may keep its goroutine, but cannot hold shutdown open or store a late result.
func (p *Processor) Shutdown(ctx context.Context) error {
	if p == nil || p.analysisQueue == nil {
		return nil
	}
	p.analysisMu.Lock()
	if !p.analysisStopping {
		p.analysisStopping = true
		close(p.analysisStop)
	}
	p.analysisMu.Unlock()

	drained := make(chan struct{})
	go func() {
		p.analysisTasks.Wait()
		close(drained)
	}()
	recoveryTimer, recoveryStart := analysisRecoveryTimer(ctx)
	if recoveryTimer != nil {
		defer recoveryTimer.Stop()
	}
	var shutdownErr error
	select {
	case <-drained:
		p.analysisCancel()
		p.analysisWorkers.Wait()
		return nil
	case <-ctx.Done():
		shutdownErr = ctx.Err()
	case <-recoveryStart:
		shutdownErr = context.DeadlineExceeded
	}

	outstanding := p.cancelAndSnapshotAnalysisRequests()
	recoveryCtx, recoveryCancel := context.WithTimeout(context.Background(), analysisShutdownRecoveryTimeout)
	defer recoveryCancel()
	p.recoverAnalysisRows(recoveryCtx, outstanding, fmt.Errorf("analysis canceled during shutdown: %w", shutdownErr))
	p.drainAnalysisQueue(recoveryCtx)
	return shutdownErr
}

func analysisRecoveryTimer(ctx context.Context) (*time.Timer, <-chan time.Time) {
	deadline, ok := ctx.Deadline()
	if !ok {
		return nil, nil
	}
	remaining := time.Until(deadline)
	if remaining <= 0 {
		timer := time.NewTimer(0)
		return timer, timer.C
	}
	reserve := remaining * 3 / 4
	if reserve > analysisShutdownRecoveryReserve {
		reserve = analysisShutdownRecoveryReserve
	}
	timer := time.NewTimer(remaining - reserve)
	return timer, timer.C
}

func (p *Processor) cancelAndSnapshotAnalysisRequests() []analyzer.Request {
	p.analysisMu.Lock()
	defer p.analysisMu.Unlock()
	// Stop new private claims while keeping active workers in the snapshot,
	// even when cancellation lets them finish immediately.
	p.analysisCancel()
	latest := make(map[int64]struct {
		id      uint64
		request analyzer.Request
	})
	for id, req := range p.analysisOutstanding {
		current, ok := latest[req.TrackID]
		if !ok || id > current.id {
			latest[req.TrackID] = struct {
				id      uint64
				request analyzer.Request
			}{id: id, request: req}
		}
	}
	requests := make([]analyzer.Request, 0, len(latest))
	for _, task := range latest {
		requests = append(requests, task.request)
	}
	return requests
}

func (p *Processor) drainAnalysisQueue(ctx context.Context) {
	for {
		select {
		case task := <-p.analysisQueue:
			p.finishAnalysisTask(task)
		case <-ctx.Done():
			return
		default:
			return
		}
	}
}

func (p *Processor) finishAnalysisTask(task analysisTask) {
	p.analysisMu.Lock()
	_, outstanding := p.analysisOutstanding[task.id]
	if task.privateSource != nil {
		trackID := task.privateSource.TrackID
		outstanding = p.privateAnalysisPending[trackID] == task.id
		if outstanding {
			delete(p.privateAnalysisPending, trackID)
		}
	}
	if outstanding {
		delete(p.analysisOutstanding, task.id)
	}
	p.analysisMu.Unlock()
	if outstanding {
		p.analysisTasks.Done()
	}
}

func (p *Processor) recoverAnalysisRows(ctx context.Context, requests []analyzer.Request, recoveryErr error) {
	if len(requests) == 0 || recoveryErr == nil {
		return
	}
	jobs := make(chan analyzer.Request, len(requests))
	for _, req := range requests {
		jobs <- req
	}
	close(jobs)

	var workers sync.WaitGroup
	workerCount := min(analysisShutdownRecoveryWorkers, len(requests))
	for range workerCount {
		workers.Add(1)
		go func() {
			defer workers.Done()
			for req := range jobs {
				p.markAnalysisSchedulingFailedWithContext(ctx, req, recoveryErr)
			}
		}()
	}
	// The SQL-backed AnalysisStore honors context cancellation. Join every
	// recovery worker so database.Close cannot race a late recovery write.
	workers.Wait()
}

func (p *Processor) markAnalysisSchedulingFailed(req analyzer.Request, scheduleErr error) {
	if p.analysisRepo == nil || scheduleErr == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	p.markAnalysisSchedulingFailedWithContext(ctx, req, scheduleErr)
}

func (p *Processor) markAnalysisSchedulingFailedWithContext(ctx context.Context, req analyzer.Request, scheduleErr error) {
	if p.analysisRepo == nil || scheduleErr == nil {
		return
	}
	provenance, _ := json.Marshal(analysisWorkProvenance(req, "analysis_queue"))
	if err := p.markAnalysisUnanswered(ctx, req, scheduleErr.Error(), provenance); err != nil && !errors.Is(err, db.ErrAnalysisResultSuperseded) {
		log.Printf("Warning: failed to release unscheduled analysis for track %d: %v", req.TrackID, err)
	}
}

// markAnalysisUnanswered keeps an interruption from looking like a bad song:
// the startup repair queues it again. Private imports recover through their
// own claims.
func (p *Processor) markAnalysisUnanswered(ctx context.Context, req analyzer.Request, errText string, provenance json.RawMessage) error {
	if req.PrivateSource != nil {
		return p.analysisRepo.MarkFailed(ctx, req.TrackID, errText, provenance)
	}
	return p.analysisRepo.MarkInterrupted(ctx, req.TrackID, errText, provenance)
}

func (p *Processor) runAnalysis(req analyzer.Request) {
	parent := p.analysisCtx
	if parent == nil {
		parent = context.Background()
	}
	ctx, cancel := context.WithTimeout(parent, 2*time.Minute)
	defer cancel()
	provenance, _ := json.Marshal(analysisWorkProvenance(req, "analyzer_client"))
	if err := p.analysisRepo.MarkAnalyzing(ctx, req.TrackID, provenance); err != nil {
		if errors.Is(err, db.ErrAnalysisResultSuperseded) {
			log.Printf("Discarded superseded analysis request for track %d", req.TrackID)
			return
		}
		if ctx.Err() != nil && !p.analysisShutdownCanceled() {
			p.markAnalysisSchedulingFailed(req, fmt.Errorf("analysis canceled before start: %w", ctx.Err()))
			return
		}
		log.Printf("Warning: failed to mark track %d analyzing: %v", req.TrackID, err)
		return
	}
	var dispatchToken string
	if proof := req.PrivateSource; proof != nil {
		dispatchToken = proof.Claim
		if err := verifyStoredPrivateImportBytes(ctx, p.storage, req.StorageKey, proof.SHA256, proof.ByteLength); err != nil {
			p.markAnalysisSchedulingFailed(req, ErrPrivateImportBytes)
			return
		}
	}
	result, err := p.analyzerClient.Analyze(ctx, req)
	if err != nil {
		if p.analysisShutdownCanceled() {
			return
		}
		terminalCtx, terminalCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer terminalCancel()
		errText := err.Error()
		if req.PrivateSource != nil {
			errText = "private canonical analysis failed"
		}
		if errors.Is(err, analyzer.ErrUnsupported) {
			_ = p.analysisRepo.MarkUnsupported(terminalCtx, req.TrackID, errText, provenance)
			return
		}
		if errors.Is(err, analyzer.ErrNoAnswer) {
			_ = p.markAnalysisUnanswered(terminalCtx, req, errText, provenance)
			return
		}
		_ = p.analysisRepo.MarkFailed(terminalCtx, req.TrackID, errText, provenance)
		return
	}
	if err := ctx.Err(); err != nil {
		if p.analysisShutdownCanceled() {
			return
		}
		terminalCtx, terminalCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer terminalCancel()
		_ = p.analysisRepo.MarkFailed(terminalCtx, req.TrackID, err.Error(), provenance)
		return
	}
	if err := p.analysisRepo.StoreResult(ctx, req.TrackID, db.AnalysisResult{
		SchemaVersion:   result.SchemaVersion,
		SummaryJSON:     result.SummaryJSON,
		ArtifactsJSON:   result.ArtifactsJSON,
		ProvenanceJSON:  result.ProvenanceJSON,
		Analyzer:        result.Analyzer,
		AnalyzerVersion: result.AnalyzerVersion,
		DispatchToken:   dispatchToken,
	}); err != nil {
		if errors.Is(err, db.ErrAnalysisResultSuperseded) {
			log.Printf("Discarded superseded analysis result for track %d", req.TrackID)
			return
		}
		log.Printf("Warning: failed to store analysis result for track %d: %v", req.TrackID, err)
		return
	}
	if p.trackRepo != nil && req.PrivateSource == nil {
		if err := p.trackRepo.ApplyAnalysisGenreHint(ctx, req.TrackID, result.SummaryJSON); err != nil {
			log.Printf("Warning: failed to apply analysis genre hint for track %d: %v", req.TrackID, err)
		}
	}
}

func (p *Processor) analysisShutdownCanceled() bool {
	p.analysisMu.Lock()
	defer p.analysisMu.Unlock()
	return p.analysisStopping && p.analysisCtx != nil && p.analysisCtx.Err() != nil
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if strings.TrimSpace(value) != "" {
			return value
		}
	}
	return ""
}

func stringValue(raw map[string]interface{}, key string) string {
	if v, ok := raw[key].(string); ok {
		return v
	}
	return ""
}

func stringValueFromMap(raw map[string]interface{}, key string) string {
	if v, ok := raw[key].(string); ok {
		return v
	}
	return ""
}

func deterministicCleanupMetadata(cleanup deterministicCleanup) map[string]interface{} {
	return map[string]interface{}{
		"raw_title":  cleanup.RawTitle,
		"raw_artist": cleanup.RawArtist,
		"title":      cleanup.Title,
		"artist":     cleanup.Artist,
		"method":     cleanup.Method,
		"applied":    cleanup.Applied,
		"confidence": cleanup.Confidence,
	}
}

func sourceDomain(sourceURL string) string {
	parsed, err := url.Parse(sourceURL)
	if err != nil {
		return ""
	}
	return parsed.Hostname()
}

func floatValue(raw map[string]interface{}, key string) float64 {
	switch v := raw[key].(type) {
	case float64:
		return v
	case int:
		return float64(v)
	case json.Number:
		f, _ := v.Float64()
		return f
	default:
		return 0
	}
}
