package storage

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	awscreds "github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/minio/minio-go/v7"
	miniocreds "github.com/minio/minio-go/v7/pkg/credentials"

	"github.com/openmusicplayer/backend/internal/config"
)

// ============================================================================
// Object Storage Client (minio-go) - metadata, uploads, and signed reads
// ============================================================================

// Client provides access to S3-compatible object storage (MinIO).
type Client struct {
	client              *minio.Client
	presignClient       *minio.Client
	privateImportClient *minio.Client
	bucket              string
}

// Config holds the configuration for the object storage client.
type Config struct {
	Endpoint       string
	PublicEndpoint string
	Region         string
	AccessKey      string
	SecretKey      string
	Bucket         string
	UseSSL         bool
}

// New creates a new object storage client.
func New(cfg *Config) (*Client, error) {
	endpoint, secure, err := minioEndpointOptions(cfg.Endpoint, cfg.UseSSL)
	if err != nil {
		return nil, fmt.Errorf("invalid minio endpoint: %w", err)
	}

	internalOptions := minio.Options{
		Creds:  miniocreds.NewStaticV4(cfg.AccessKey, cfg.SecretKey, ""),
		Region: minioRegion(cfg.Region),
		Secure: secure,
	}
	transport, err := minio.DefaultTransport(secure)
	if err != nil {
		return nil, fmt.Errorf("failed to create minio transport: %w", err)
	}
	readOptions := internalOptions
	readOptions.Transport = privateImportTransport{playbackSourceReadTransport{transport}}
	client, err := minio.New(endpoint, &readOptions)
	if err != nil {
		return nil, fmt.Errorf("failed to create minio client: %w", err)
	}
	presignClient := client
	if strings.TrimSpace(cfg.PublicEndpoint) != "" {
		publicEndpoint, publicSecure, err := minioEndpointOptions(cfg.PublicEndpoint, cfg.UseSSL)
		if err != nil {
			return nil, fmt.Errorf("invalid minio public endpoint: %w", err)
		}
		presignClient, err = minio.New(publicEndpoint, &minio.Options{
			Creds:  miniocreds.NewStaticV4(cfg.AccessKey, cfg.SecretKey, ""),
			Region: minioRegion(cfg.Region),
			Secure: publicSecure,
		})
		if err != nil {
			return nil, fmt.Errorf("failed to create minio presign client: %w", err)
		}
	}

	// MinIO counts attempts, including the first, in MaxRetries. Create-only
	// source writes and private cleanup policy/delete calls are one-shot;
	// ordinary storage and presign keep their defaults.
	privateImportOptions := readOptions
	privateImportOptions.MaxRetries = 1
	privateImportClient, err := minio.New(endpoint, &privateImportOptions)
	if err != nil {
		return nil, fmt.Errorf("failed to create minio private import client: %w", err)
	}

	return &Client{
		client:              client,
		presignClient:       presignClient,
		privateImportClient: privateImportClient,
		bucket:              cfg.Bucket,
	}, nil
}

func minioRegion(region string) string {
	region = strings.TrimSpace(region)
	if region == "" {
		return "us-east-1"
	}
	return region
}

func minioEndpointOptions(endpoint string, defaultSecure bool) (string, bool, error) {
	endpoint = strings.TrimSpace(endpoint)
	if endpoint == "" {
		return "", defaultSecure, fmt.Errorf("endpoint must not be empty")
	}

	if strings.Contains(endpoint, "://") {
		parsed, err := url.Parse(endpoint)
		if err != nil {
			// url.Error includes the original URL, potentially including credentials.
			return "", defaultSecure, fmt.Errorf("malformed endpoint URL")
		}
		if parsed.Scheme != "http" && parsed.Scheme != "https" {
			return "", defaultSecure, fmt.Errorf("unsupported scheme %q", parsed.Scheme)
		}
		if parsed.Host == "" {
			return "", defaultSecure, fmt.Errorf("host must not be empty")
		}
		if parsed.User != nil || strings.ContainsAny(endpoint, "?#") {
			return "", defaultSecure, fmt.Errorf("userinfo, query and fragment are not supported in endpoint")
		}
		if parsed.Path != "" && parsed.Path != "/" {
			return "", defaultSecure, fmt.Errorf("path prefixes are not supported in endpoint")
		}
		if port := parsed.Port(); port != "" {
			n, err := strconv.Atoi(port)
			if err != nil || n < 1 || n > 65535 {
				return "", defaultSecure, fmt.Errorf("invalid endpoint port")
			}
		}
		return parsed.Host, parsed.Scheme == "https", nil
	}

	return endpoint, defaultSecure, nil
}

// ObjectInfo contains metadata about a stored object.
type ObjectInfo struct {
	Size        int64
	ContentType string
	ETag        string
}

// StatObject returns metadata about an object without downloading it.
func (c *Client) StatObject(ctx context.Context, key string) (*ObjectInfo, error) {
	info, err := c.client.StatObject(ctx, c.bucket, key, minio.StatObjectOptions{})
	if err != nil {
		return nil, fmt.Errorf("failed to stat object %s: %w", key, err)
	}

	return &ObjectInfo{
		Size:        info.Size,
		ContentType: info.ContentType,
		ETag:        info.ETag,
	}, nil
}

// IsObjectNotFound recognizes the SDK's NoSuchKey classification. The SDK
// can infer it from an untyped HEAD 404; do not use it as custody evidence.
func IsObjectNotFound(err error) bool {
	var response minio.ErrorResponse
	if errors.As(err, &response) {
		return response.Code == "NoSuchKey"
	}
	var responsePtr *minio.ErrorResponse
	return errors.As(err, &responsePtr) && responsePtr != nil && responsePtr.Code == "NoSuchKey"
}

// GetObject retrieves an entire object from storage.
func (c *Client) GetObject(ctx context.Context, key string) (io.ReadCloser, *ObjectInfo, error) {
	obj, err := c.client.GetObject(ctx, c.bucket, key, minio.GetObjectOptions{})
	if err != nil {
		return nil, nil, fmt.Errorf("failed to get object %s: %w", key, err)
	}

	info, err := obj.Stat()
	if err != nil {
		obj.Close()
		return nil, nil, fmt.Errorf("failed to stat object %s: %w", key, err)
	}

	return obj, &ObjectInfo{
		Size:        info.Size,
		ContentType: info.ContentType,
		ETag:        info.ETag,
	}, nil
}

// GetObjectRange retrieves a byte range from an object.
// start and end are inclusive byte positions (e.g., bytes 0-499 gets first 500 bytes).
func (c *Client) GetObjectRange(ctx context.Context, key string, start, end int64) (io.ReadCloser, error) {
	opts := minio.GetObjectOptions{}
	if err := opts.SetRange(start, end); err != nil {
		return nil, fmt.Errorf("invalid range %d-%d: %w", start, end, err)
	}

	obj, err := c.client.GetObject(ctx, c.bucket, key, opts)
	if err != nil {
		return nil, fmt.Errorf("failed to get object range %s [%d-%d]: %w", key, start, end, err)
	}

	return obj, nil
}

// ObjectExists checks if an object exists in storage.
func (c *Client) ObjectExists(ctx context.Context, key string) (bool, error) {
	_, err := c.client.StatObject(ctx, c.bucket, key, minio.StatObjectOptions{})
	if err != nil {
		errResp := minio.ToErrorResponse(err)
		if errResp.Code == "NoSuchKey" {
			return false, nil
		}
		return false, fmt.Errorf("failed to check object existence %s: %w", key, err)
	}
	return true, nil
}

// PresignGetObject returns a short-lived bearer URL for directly reading an object.
// Callers must not log the returned URL.
func (c *Client) PresignGetObject(ctx context.Context, key string, expires time.Duration) (string, error) {
	if expires <= 0 {
		return "", fmt.Errorf("presign expiry must be positive")
	}

	u, err := c.presignClient.PresignedGetObject(ctx, c.bucket, key, expires, url.Values{})
	if err != nil {
		return "", fmt.Errorf("failed to presign object %s: %w", key, err)
	}
	return u.String(), nil
}

// PutObject uploads an object to storage.
func (c *Client) PutObject(ctx context.Context, key string, reader io.Reader, size int64, contentType string) error {
	if strings.HasPrefix(key, downloadSourcePrefix) || strings.HasPrefix(key, catalogAudioPrefix) {
		return fmt.Errorf("source objects require a create-only upload")
	}
	opts := minio.PutObjectOptions{
		ContentType: contentType,
	}

	_, err := c.client.PutObject(ctx, c.bucket, key, reader, size, opts)
	if err != nil {
		return fmt.Errorf("failed to put object %s: %w", key, err)
	}

	return nil
}

// PutPrivateImportObject makes one conditional, single-part upload to a
// previously reserved attempt key. A failed response is uncertain: the
// caller must not replay the write or authorize deletion on that basis.
func (c *Client) PutPrivateImportObject(ctx context.Context, key string, reader io.Reader, size int64) error {
	if strings.HasPrefix(key, downloadSourcePrefix) || strings.HasPrefix(key, catalogAudioPrefix) {
		return fmt.Errorf("source key is not a private import attempt")
	}
	if err := c.putObjectOnce(ctx, key, reader, size, "audio/mpeg"); err != nil {
		return privatePutError{err}
	}
	return nil
}

func (c *Client) putObjectOnce(ctx context.Context, key string, reader io.Reader, size int64, contentType string) error {
	opts := minio.PutObjectOptions{ContentType: contentType, DisableMultipart: true}
	opts.SetMatchETagExcept("*")
	// The spool belongs to the producer. Hiding Seek alone does not prevent
	// replay: the SDK wraps readers in an io.Seeker with a no-op Seek.
	// Use the one-attempt client, with the SDK's redirect refusal intact.
	_, err := c.privateImportClient.PutObject(ctx, c.bucket, key, struct{ io.Reader }{reader}, size, opts)
	return err
}

// The cause can contain the attempted key (in an SDK or transport message).
// Keep it available to errors.Is/As, not in the displayed error context.
type privatePutError struct{ cause error }

func (e privatePutError) Error() string { return "private intake object Put failed" }
func (e privatePutError) Unwrap() error { return e.cause }

// DeleteObject removes an object from storage.
func (c *Client) DeleteObject(ctx context.Context, key string) error {
	err := c.client.RemoveObject(ctx, c.bucket, key, minio.RemoveObjectOptions{})
	if err != nil {
		return fmt.Errorf("failed to delete object %s: %w", key, err)
	}
	return nil
}

// EnsureBucket creates the bucket if it doesn't exist.
func (c *Client) EnsureBucket(ctx context.Context) error {
	exists, err := c.client.BucketExists(ctx, c.bucket)
	if err != nil {
		return fmt.Errorf("failed to check bucket existence: %w", err)
	}

	if !exists {
		err = c.client.MakeBucket(ctx, c.bucket, minio.MakeBucketOptions{})
		if err != nil {
			return fmt.Errorf("failed to create bucket %s: %w", c.bucket, err)
		}
	}

	return nil
}

// Bucket returns the bucket name.
func (c *Client) Bucket() string {
	return c.bucket
}

// Ping checks if the storage is accessible by verifying bucket exists.
func (c *Client) Ping(ctx context.Context) error {
	_, err := c.client.BucketExists(ctx, c.bucket)
	return err
}

// ============================================================================
// S3Storage (aws-sdk-go-v2) - for uploads with deduplication
// ============================================================================

// TrackMetadata contains the metadata used for identity hash generation
type TrackMetadata struct {
	Title      string `json:"title"`
	Artist     string `json:"artist,omitempty"`
	Album      string `json:"album,omitempty"`
	DurationMs int    `json:"duration_ms,omitempty"`
}

// UploadResult contains the result of an upload operation
type UploadResult struct {
	StorageKey   string `json:"storage_key"`
	IdentityHash string `json:"identity_hash"`
	IsNew        bool   `json:"is_new"` // false if file already existed (deduplicated)
}

// Storage defines the interface for audio file storage
type Storage interface {
	// Upload uploads an audio file to storage with deduplication
	Upload(ctx context.Context, filePath string, metadata TrackMetadata) (*UploadResult, error)
	// Exists checks if a file exists in storage by identity hash
	Exists(ctx context.Context, identityHash string) (bool, error)
	// GetURL returns the URL for accessing a stored file
	GetURL(ctx context.Context, identityHash string) (string, error)
	// Delete removes a file from storage
	Delete(ctx context.Context, identityHash string) error
}

// S3Storage implements Storage using S3-compatible storage (AWS S3 or MinIO)
type S3Storage struct {
	client *s3.Client
	bucket string
}

// NewS3Storage creates a new S3Storage instance
func NewS3Storage(cfg *config.Config) (*S3Storage, error) {
	// Create S3 client with static credentials and custom endpoint for MinIO
	opts := s3.Options{
		Region:       cfg.S3Region,
		Credentials:  awscreds.NewStaticCredentialsProvider(cfg.S3AccessKey, cfg.S3SecretKey, ""),
		UsePathStyle: cfg.S3UsePathStyle, // Required for MinIO
	}

	// Set custom endpoint for MinIO/non-AWS S3
	if cfg.S3Endpoint != "" {
		opts.BaseEndpoint = aws.String(cfg.S3Endpoint)
	}

	client := s3.New(opts)

	return &S3Storage{
		client: client,
		bucket: cfg.S3Bucket,
	}, nil
}

// GenerateIdentityHash creates a unique hash for track deduplication
// Based on normalized title, artist, and duration
func GenerateIdentityHash(metadata TrackMetadata) string {
	// Normalize strings: lowercase, trim whitespace
	normalizedTitle := strings.ToLower(strings.TrimSpace(metadata.Title))
	normalizedArtist := strings.ToLower(strings.TrimSpace(metadata.Artist))

	// Create deterministic string for hashing
	// Format: title|artist|duration_ms
	hashInput := fmt.Sprintf("%s|%s|%d", normalizedTitle, normalizedArtist, metadata.DurationMs)

	hash := sha256.Sum256([]byte(hashInput))
	return hex.EncodeToString(hash[:])
}

// storageKey returns the S3 key for a given identity hash
func (s *S3Storage) storageKey(identityHash string) string {
	return fmt.Sprintf("audio/%s/audio.mp3", identityHash)
}

// metadataKey returns the S3 key for metadata JSON
func (s *S3Storage) metadataKey(identityHash string) string {
	return fmt.Sprintf("audio/%s/metadata.json", identityHash)
}

// Upload uploads an audio file to S3 with deduplication
func (s *S3Storage) Upload(ctx context.Context, filePath string, metadata TrackMetadata) (*UploadResult, error) {
	// Generate identity hash for deduplication
	identityHash := GenerateIdentityHash(metadata)

	// Check if file already exists
	exists, err := s.Exists(ctx, identityHash)
	if err != nil {
		return nil, fmt.Errorf("failed to check existence: %w", err)
	}

	if exists {
		// File already exists, skip upload (deduplication)
		return &UploadResult{
			StorageKey:   s.storageKey(identityHash),
			IdentityHash: identityHash,
			IsNew:        false,
		}, nil
	}

	// Open the file for upload
	file, err := os.Open(filePath)
	if err != nil {
		return nil, fmt.Errorf("failed to open file: %w", err)
	}
	defer file.Close()

	// Get file info for content length
	fileInfo, err := file.Stat()
	if err != nil {
		return nil, fmt.Errorf("failed to stat file: %w", err)
	}

	// Upload audio file
	audioKey := s.storageKey(identityHash)
	_, err = s.client.PutObject(ctx, &s3.PutObjectInput{
		Bucket:        aws.String(s.bucket),
		Key:           aws.String(audioKey),
		Body:          file,
		ContentLength: aws.Int64(fileInfo.Size()),
		ContentType:   aws.String("audio/mpeg"),
	})
	if err != nil {
		return nil, fmt.Errorf("failed to upload audio: %w", err)
	}

	// Upload metadata JSON
	metadataJSON, err := json.Marshal(metadata)
	if err != nil {
		return nil, fmt.Errorf("failed to marshal metadata: %w", err)
	}

	metaKey := s.metadataKey(identityHash)
	_, err = s.client.PutObject(ctx, &s3.PutObjectInput{
		Bucket:      aws.String(s.bucket),
		Key:         aws.String(metaKey),
		Body:        strings.NewReader(string(metadataJSON)),
		ContentType: aws.String("application/json"),
	})
	if err != nil {
		// Try to clean up the audio file if metadata upload fails
		_ = s.Delete(ctx, identityHash)
		return nil, fmt.Errorf("failed to upload metadata: %w", err)
	}

	// Clean up temp file after successful upload
	if err := os.Remove(filePath); err != nil {
		// Log but don't fail - the upload succeeded
		fmt.Printf("warning: failed to remove temp file %s: %v\n", filePath, err)
	}

	return &UploadResult{
		StorageKey:   audioKey,
		IdentityHash: identityHash,
		IsNew:        true,
	}, nil
}

// Exists checks if a file exists in S3 by identity hash
func (s *S3Storage) Exists(ctx context.Context, identityHash string) (bool, error) {
	key := s.storageKey(identityHash)
	_, err := s.client.HeadObject(ctx, &s3.HeadObjectInput{
		Bucket: aws.String(s.bucket),
		Key:    aws.String(key),
	})
	if err != nil {
		// Check if error is "not found"
		var notFound *types.NotFound
		if ok := isNotFoundError(err); ok {
			return false, nil
		}
		// Also check for NoSuchKey
		var noSuchKey *types.NoSuchKey
		if isNoSuchKeyError(err) {
			return false, nil
		}
		_, _ = notFound, noSuchKey // suppress unused warnings
		return false, fmt.Errorf("failed to check existence: %w", err)
	}
	return true, nil
}

// isNotFoundError checks if the error indicates the object was not found
func isNotFoundError(err error) bool {
	if err == nil {
		return false
	}
	return strings.Contains(err.Error(), "NotFound") ||
		strings.Contains(err.Error(), "not found") ||
		strings.Contains(err.Error(), "404")
}

// isNoSuchKeyError checks if the error indicates NoSuchKey
func isNoSuchKeyError(err error) bool {
	if err == nil {
		return false
	}
	return strings.Contains(err.Error(), "NoSuchKey")
}

// GetURL returns the URL for accessing a stored file
func (s *S3Storage) GetURL(ctx context.Context, identityHash string) (string, error) {
	key := s.storageKey(identityHash)

	// For MinIO/S3 with public access, construct direct URL
	// In production, you might want to use presigned URLs
	return fmt.Sprintf("%s/%s", s.bucket, key), nil
}

// Delete removes a file and its metadata from S3
func (s *S3Storage) Delete(ctx context.Context, identityHash string) error {
	// Delete audio file
	audioKey := s.storageKey(identityHash)
	_, err := s.client.DeleteObject(ctx, &s3.DeleteObjectInput{
		Bucket: aws.String(s.bucket),
		Key:    aws.String(audioKey),
	})
	if err != nil {
		return fmt.Errorf("failed to delete audio: %w", err)
	}

	// Delete metadata file
	metaKey := s.metadataKey(identityHash)
	_, err = s.client.DeleteObject(ctx, &s3.DeleteObjectInput{
		Bucket: aws.String(s.bucket),
		Key:    aws.String(metaKey),
	})
	if err != nil {
		return fmt.Errorf("failed to delete metadata: %w", err)
	}

	return nil
}

// UploadFromReader uploads an audio file from an io.Reader
func (s *S3Storage) UploadFromReader(ctx context.Context, reader io.Reader, contentLength int64, metadata TrackMetadata) (*UploadResult, error) {
	// Generate identity hash for deduplication
	identityHash := GenerateIdentityHash(metadata)

	// Check if file already exists
	exists, err := s.Exists(ctx, identityHash)
	if err != nil {
		return nil, fmt.Errorf("failed to check existence: %w", err)
	}

	if exists {
		return &UploadResult{
			StorageKey:   s.storageKey(identityHash),
			IdentityHash: identityHash,
			IsNew:        false,
		}, nil
	}

	// Upload audio file
	audioKey := s.storageKey(identityHash)
	_, err = s.client.PutObject(ctx, &s3.PutObjectInput{
		Bucket:        aws.String(s.bucket),
		Key:           aws.String(audioKey),
		Body:          reader,
		ContentLength: aws.Int64(contentLength),
		ContentType:   aws.String("audio/mpeg"),
	})
	if err != nil {
		return nil, fmt.Errorf("failed to upload audio: %w", err)
	}

	// Upload metadata JSON
	metadataJSON, err := json.Marshal(metadata)
	if err != nil {
		return nil, fmt.Errorf("failed to marshal metadata: %w", err)
	}

	metaKey := s.metadataKey(identityHash)
	_, err = s.client.PutObject(ctx, &s3.PutObjectInput{
		Bucket:      aws.String(s.bucket),
		Key:         aws.String(metaKey),
		Body:        strings.NewReader(string(metadataJSON)),
		ContentType: aws.String("application/json"),
	})
	if err != nil {
		_ = s.Delete(ctx, identityHash)
		return nil, fmt.Errorf("failed to upload metadata: %w", err)
	}

	return &UploadResult{
		StorageKey:   audioKey,
		IdentityHash: identityHash,
		IsNew:        true,
	}, nil
}
