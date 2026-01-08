-- 1. Logs
ALTER TABLE otel.otel_logs 
    MODIFY TTL TimestampTime + INTERVAL 3 MONTH;

-- 2. Metrics (Histogram)
ALTER TABLE otel.otel_metrics_exp_histogram 
    MODIFY TTL TimeUnix + INTERVAL 3 MONTH;

-- 3. Metrics (Gauge)
ALTER TABLE otel.otel_metrics_gauge 
    MODIFY TTL TimeUnix + INTERVAL 3 MONTH;

-- 4. Metrics (Histogram - Standard)
ALTER TABLE otel.otel_metrics_histogram 
    MODIFY TTL TimeUnix + INTERVAL 3 MONTH;

-- 5. Metrics (Sum)
ALTER TABLE otel.otel_metrics_sum 
    MODIFY TTL TimeUnix + INTERVAL 3 MONTH;

-- 6. Metrics (Summary)
ALTER TABLE otel.otel_metrics_summary 
    MODIFY TTL TimeUnix + INTERVAL 3 MONTH;

-- 7. Traces
ALTER TABLE otel.otel_traces 
    MODIFY TTL Timestamp + INTERVAL 3 MONTH;

-- 8. Trace ID Lookup
ALTER TABLE otel.otel_traces_trace_id_ts 
    MODIFY TTL Start + INTERVAL 3 MONTH;