# Document Search MCP Server

## 1. Introduction

The **Document Search MCP Server** is an AI-powered document retrieval service built specifically for SEC regulatory filings and earnings call transcripts. It automates the complete lifecycle of corporate document research:

1. **Ingest** — Given any stock ticker, the server resolves the company's SEC CIK identifier, downloads its 10-K annual reports, 10-Q quarterly reports, 8-K current reports, and earnings call transcripts from live data sources, then parses, chunks, and embeds all content into a persistent hybrid database.

2. **Retrieve** — Incoming natural-language questions are answered through a 6-step hybrid retrieval pipeline: metadata pre-filtering → dual vector + BM25 search → Reciprocal Rank Fusion → cross-encoder reranking → deduplication → parent document expansion.

3. **Serve** — Retrieved content is served in two ways: as a structured **MCP tool** that any LLM agent can call over HTTP/SSE, and through a full-featured **REST API** + **React web UI** for direct human interaction.

The server is designed for production reliability: ingestion is idempotent (registry-checked), crash-safe (stale in-progress markers are auto-reset on startup), and lock-protected (per-ticker concurrent ingestion is serialized). Data persists across restarts via a ChromaDB SQLite backend and a JSON hybrid index.

### Relationship to Stock Analyst Consensus AI Suite

In the [Stock Analyst Consensus AI Suite](https://github.com/skawakamNY/stock-analysis-app), the Research, Financial, and Risk analyst agents call the MCP tool exposed by this server to retrieve grounded factual context from SEC filings before generating their investment reports.

---

## 2. Functional Specification

### 2.1 Document Ingestion

- **Ticker-triggered ingestion**: Enter any NYSE/NASDAQ stock ticker (e.g. `NVDA`, `AAPL`) to trigger the full ingestion pipeline. Multiple tickers can be comma-separated (up to 3,000).
- **SEC EDGAR integration**: CIK resolution via `https://www.sec.gov/files/company_tickers.json`. Filing metadata and HTML documents downloaded directly from EDGAR.
- **Earnings call transcripts**: Fetched from [filingapi.dev](https://filingapi.dev) via its REST API. Cached locally for 24 hours to avoid redundant calls.
- **Configurable ingestion depth**: Control how many years of 10-Ks, quarters of 10-Qs/earnings calls, and days of 8-Ks are loaded via environment variables.
- **Incremental / idempotent**: A JSON registry (`vector_db_registry.json`) tracks the filing date and ingestion status of every document. Already-ingested filings are skipped on subsequent runs.
- **Crash recovery**: Stale `in_progress` markers left by crashed or killed processes are automatically cleared on server startup.

### 2.2 Hybrid Retrieval

- **Dual-index search**: Every query is answered by running both ChromaDB semantic vector search (cosine similarity on Gemini `text-embedding-004` embeddings) and BM25 keyword search (rank_bm25 `BM25Okapi`, k1=1.5, b=0.75) in parallel.
- **Reciprocal Rank Fusion (RRF)**: Vector and lexical result lists are merged using the standard RRF formula (`score = sum(1/(rrf_k + rank))`, rrf_k=60). Documents appearing in both lists are boosted.
- **Cross-encoder reranking**: Final candidates are scored as `0.3 x RRF + 0.7 x keyword_coverage` and sorted by this composite score.
- **Parent document retrieval**: Child chunks (~800 chars) are used for ranking, but the full parent section (up to 30,000 chars) is returned as context for LLM consumption.
- **Metadata filtering**: All searches are optionally pre-scoped to `ticker` + `form_type` to prevent cross-company or cross-filing-type contamination.

### 2.3 MCP Tool Interface

- Exposes a tool over the **Model Context Protocol** using HTTP **Server-Sent Events** (SSE) transport at `/sse`.
- Any MCP-compatible LLM framework (LangChain, LangGraph, Google ADK, etc.) can call this tool by pointing its MCP client to `http://<host>:<port>/sse`.
- Supported `form_type` values: `10-K`, `10-Q`, `8-K`, `Earnings`.

### 2.4 REST API

A complete FastAPI REST interface allows headless integration with any backend system:

| Endpoint | Method | Description |
|----------|--------|-------------|
| `/api/ingest` | POST | Trigger document ingestion for one or more tickers |
| `/api/query` | POST | Run a RAG pipeline query and receive ranked candidates |
| `/api/registry` | GET | Inspect the current ingestion registry (all tickers + statuses) |
| `/api/ingestion-progress` | GET | Query ingestion progress per ticker from SQLite |
| `/api/inspect` | GET | Browse raw ChromaDB collection contents |
| `/api/delete-ticker` | POST | Remove all vector and metadata records for a ticker |
| `/api/eval` | POST | Run the built-in retrieval evaluation suite |
| `/health` | GET | Liveness probe — returns `{"status": "ok"}` |

### 2.5 Chroma Explorer Web UI

GUI served from the same server at `/chroma` provides:

- **Ingest panel**: Trigger ingestion by ticker with form-type selection.
- **Registry viewer**: Scrollable table showing all ingested tickers, form types, filing dates, and statuses.
- **Search & RAG Pipeline tab**: Type a natural-language query, filter by ticker and form type, set candidate count, and step through a 6-step pipeline visualiser showing which retrieval stage is active. View ranked document chunks with metadata and scores.
- **Evaluation Dashboard**: Run the built-in MRR evaluation suite against benchmark queries.
- **Database Inspector**: Browse raw ChromaDB collection contents and document metadata.
- **Delete panel**: Remove all embeddings for a chosen ticker.

---

## 3. Architecture Overview

```mermaid
graph TD
    subgraph Clients
        A[LangGraph / ADK Agent] -->|MCP SSE - doc_rag_search| MCP
        B[React UI - /chroma] -->|REST API| FastAPI
        C[External API Client] -->|REST /api/*| FastAPI
    end

    subgraph Document Search MCP Server - Port 8010 (default)
        FastAPI[FastAPI App]
        MCP[FastMCP SSE Endpoint - /sse]
        FastAPI -->|lifespan| MCP

        FastAPI --> IngestPipeline
        FastAPI --> RetrievalPipeline
        MCP --> IngestPipeline
        MCP --> RetrievalPipeline

        subgraph IngestPipeline
            CIK[CIK Resolution - SEC EDGAR]
            DL[SECDownloader]
            Parser[SECParser - HTML to Text + Table MD]
            Chunker[SemanticChunker - 800 char chunks]
            Registry[IngestionRegistry - vector_db_registry.json]
            CIK --> DL --> Parser --> Chunker --> Registry
        end

        subgraph RetrievalPipeline
            Hybrid[HybridSearcher]
            BM25[BM25Okapi Index]
            Chroma[ChromaDB PersistentClient]
            Reranker[CrossEncoderReranker]
            Parent[Parent Document Store]
            Supervisor[MultiAgentSupervisor]
            Hybrid --> BM25
            Hybrid --> Chroma
            Hybrid --> Reranker --> Parent --> Supervisor
        end
    end

    subgraph Storage
        SQLiteC[(chroma.sqlite3 - ChromaDB)]
        HybridJSON[(hybrid_index_meta.json - BM25 corpus)]
        RegistryJSON[(vector_db_registry.json)]
        ProgressDB[(consensus_reports.db - SQLite)]
        Staging[(download_staging/ - raw HTML / JSON)]
    end

    Chunker --> SQLiteC
    Chunker --> HybridJSON
    Registry --> RegistryJSON
    DL --> Staging
    FastAPI --> ProgressDB

    subgraph External Sources
        EDGAR[SEC EDGAR API]
        FilingAPI[filingapi.dev - Earnings Transcripts]
        GeminiEmbed[Google Gemini text-embedding-004]
    end

    DL --> EDGAR
    DL --> FilingAPI
    Chunker --> GeminiEmbed
```

### Component Responsibilities

| Component | File | Responsibility |
|-----------|------|----------------|
| `FastAPI` app | `document_search.py` | REST API, static file serving, SSE MCP mount |
| `FastMCP` SSE | `document_search.py` | MCP protocol transport, exposes a tool |
| `IngestionRegistry` | `document_search.py` | Tracks filing download/ingestion lifecycle in JSON |
| `SECDownloader` | `document_search.py` | Fetches metadata and HTML from SEC EDGAR |
| `EarningsCallManager` | `document_search.py` | Fetches/caches transcripts from filingapi.dev |
| `SECParser` | `document_search.py` | HTML to plaintext + Markdown tables, SEC item detection |
| `SemanticChunker` | `document_search.py` | Splits sections into ~800-char chunks with 150-char overlap |
| `HybridSearcher` | `document_search.py` | Dual ChromaDB + BM25 index, RRF fusion, parent doc store |
| `CrossEncoderReranker` | `document_search.py` | Scores candidates: 0.3 x RRF + 0.7 x keyword_coverage |
| `MultiAgentSupervisor` | `document_search.py` | Orchestrates IngestionAgent -> RetrievalAgent -> AnalystAgent |
| `db_helper.py` | `app/database/db_helper.py` | SQLite ingestion progress persistence |
| `ChromaExplorer.jsx` | `frontend/src/ChromaExplorer.jsx` | React UI for search, ingest, eval, and inspection |

---

## 4. Document Ingestion Pipeline

### 4.1 Overview

The pipeline is triggered automatically whenever a ticker is queried by agents or the `/api/ingest` REST endpoint. Ingestion is idempotent — the registry is checked before every action.

```mermaid
flowchart TD
    A([Ticker Symbol Received]) --> B[Resolve CIK via SEC EDGAR API]
    B --> C[Fetch Filings Metadata JSON]
    C --> D{Check IngestionRegistry for each filing date}
    D -- Already Ingested --> E([Skip - No Re-ingestion])
    D -- Not Downloaded --> F[Mark Status: download_in_progress]
    F --> G[Parallel Download files locally via asyncio.gather]
    G --> H[Save HTML / JSON to download_staging/]
    H --> I[Mark Status: downloaded]
    D -- Downloaded but Not Ingested --> I
    I --> J[Mark Status: ingest_in_progress]
    J --> K[Parse HTML, Detect SEC Items, Chunk, Embed]
    K --> L[Register Parent Document in parent_docs]
    K --> M[HybridSearcher.ingest_chunks]

    subgraph Dual Index Persistence
        M --> N[ChromaDB PersistentClient - sec_filings collection]
        M --> O[BM25Okapi Corpus - hybrid_index_meta.json]
    end

    N & O --> P[IngestionRegistry.update_registry - Mark Status: ingested]
    P --> Q([Ingestion Complete])
```

### 4.2 Stage-by-Stage Breakdown

#### Stage 1 — CIK Resolution
`get_cik_from_ticker()` resolves the ticker to an SEC CIK. It checks a static lookup map first, then falls back to the SEC EDGAR Company Tickers JSON endpoint.

#### Stage 2 — Filings Metadata
`SECDownloader.get_filings_metadata()` fetches the complete submissions history from `https://data.sec.gov/submissions/CIK<cik>.json`, which lists every filing's accession number, form type, filing date, and primary document filename.

#### Stage 3 — Registry Check & Local Staging
`IngestionRegistry` manages `vector_db_registry.json`:

| Registry Field | Description |
|----------------|-------------|
| `filing_date`  | Date of the SEC filing (YYYY-MM-DD) |
| `status`       | `download_in_progress` -> `downloaded` -> `ingest_in_progress` -> `ingested` |
| `local_path`   | Path to the locally staged source document |
| `updated_at`   | Timestamp of the last lifecycle state change |

#### Stage 4 — Parallel Download
`async_ingest_all_corporate_data()` downloads all filings concurrently using `asyncio.gather`:

| Coroutine | Filing Type | Source | Configurable Count |
|-----------|-------------|--------|-------------------|
| `async_fetch_and_parse()` | 10-K Annual Reports | SEC EDGAR HTML | `NUM_YEARS_TO_LOAD_10K` |
| `async_fetch_and_parse_10q()` | 10-Q Quarterly Reports | SEC EDGAR HTML | `NUM_QUARTERS_TO_LOAD_10Q` |
| `async_fetch_and_parse_8k()` | 8-K Current Reports | SEC EDGAR HTML | `NUM_DAYS_TO_LOAD_8K` |
| `async_fetch_and_parse_earnings_call()` | Earnings Transcripts | filingapi.dev JSON | `NUM_QUARTERS_TO_LOAD_EARNINGS_CALLS` |

#### Stage 4a — Earnings Call Transcript Source (filingapi.dev)

Earnings transcripts are fetched from **[filingapi.dev](https://filingapi.dev)**:

```
GET https://filingapi.dev/v1/transcripts/{ticker_lowercase}
X-API-Key: <FILING_API_KEY>
```

The raw JSON response is cached at `transcripts_cache_{TICKER}.json` in the project root and reused if less than 24 hours old. To swap providers, replace `EarningsCallManager.fetch_transcripts_raw` with any callable `(ticker_clean: str) -> str`.

#### Stage 5 — HTML Parsing & Table Conversion
`SECParser.parse_html_to_text()` strips HTML tags and converts all `<table>` elements into Markdown pipe-table format before embedding — preserving financial table structure for LLM reasoning. Falls back to regex stripping if BeautifulSoup is unavailable.

#### Stage 6 — SEC Item Section Detection
Three specialized detectors split each filing into its named sections:

- **10-K** (`detect_sec_items()`): All 16 standard 10-K items (Item 1 Business, Item 1A Risk Factors, Item 7 MD&A, Item 8 Financial Statements, etc.) using dynamic line-based regex with loose-regex fallback and heuristic segmenter.
- **10-Q** (`detect_10q_items()`): Part I and Part II items (Financial Statements, MD&A, Risk Factors, Controls & Procedures).
- **8-K** (`detect_8k_items()`): Numeric items (2.02 Results of Operations, 9.01 Financial Exhibits, etc.).
- **Earnings Calls**: Parsed from structured JSON speaker-turn sections, combining adjacent turns up to ~1,200 chars.

#### Stage 7 — Semantic Chunking & Metadata Enrichment
`SemanticChunker.chunk_section()` splits each section by paragraph boundaries, accumulating up to 800 characters with 150-character overlap. Each chunk receives:

```json
{
  "ticker": "NVDA",
  "form_type": "10-K",
  "item_name": "Risk Factors",
  "filing_date": "2026-02-25",
  "cik": "0001045810",
  "url": "https://www.sec.gov/Archives/...",
  "paragraph_index": 3,
  "char_count": 754,
  "word_count": 131
}
```

#### Stage 8 — Parent Document Registration
Before chunking, the full plaintext of each section is stored in `HybridSearcher.parent_docs` (keyed by `(ticker, form_type, item_name)`) and serialized to `hybrid_index_meta.json`. At query time the full parent section (up to 30,000 chars) replaces the child chunk as LLM context.

#### Stage 9 — Dual-Index Persistence

| Index | Technology | Storage Location | Purpose |
|-------|------------|-----------------|---------|
| **Vector Index** | ChromaDB `PersistentClient` | `app/database/chroma.sqlite3` | Semantic similarity search |
| **Lexical Index** | BM25Okapi (`rank_bm25`) | `app/database/hybrid_index_meta.json` | Keyword (term frequency) matching |

ChromaDB uses the `sec_filings` collection with Gemini `text-embedding-004` embeddings.

#### Stage 10 — Registry Finalization
`IngestionRegistry.update_registry()` marks the filing as `ingested` with a precise timestamp. Ingestion progress is also written to `consensus_reports.db` (SQLite) for visibility via the `/api/ingestion-progress` endpoint.

---

## 5. RAG Data Flow — Query-Time Retrieval

When the MCP tool or `/api/query` REST endpoint is called, the following pipeline executes:

```mermaid
flowchart TD
    A([Query + Ticker + FormType received]) --> B[Trigger ingestion if not already done]
    B --> C[MultiAgentSupervisor.run_agent_workflow]

    C --> D[IngestionAgent Node - Verify vector store is active]
    D --> E[RetrievalAgent Node]

    subgraph Hybrid Retrieval
        E --> F[Build metadata_filter - ticker + form_type]
        F --> G[ChromaDB Vector Search - Top 2xK semantic candidates]
        F --> H[BM25 Lexical Search - Top 2xK keyword candidates]
        G & H --> I[Reciprocal Rank Fusion - score = sum 1 divided by rrf_k+rank+1]
        I --> J[CrossEncoderReranker - 0.3 x RRF + 0.7 x keyword coverage]
        J --> K[Deduplicate chunks]
        K --> L[Parent Document Expansion - Full section up to 30K chars]
    end

    L --> M[AnalystAgent Node - Format context blocks with source citations]
    M --> N([Return synthesized answer string])
```

### Retrieval Steps Explained

| Step | Detail |
|------|--------|
| **1. Metadata Pre-filter** | Queries are scoped to `ticker` + `form_type`. ChromaDB uses a `where` clause; BM25 applies a post-filter pass. |
| **2. Vector Search** | ChromaDB queries `sec_filings` for top `2xK` semantically closest chunks using cosine similarity. |
| **3. BM25 Lexical Search** | BM25Okapi (k1=1.5, b=0.75) scores all chunks, returning top `2xK` keyword matches. |
| **4. Reciprocal Rank Fusion** | Merges both lists: `score += 1 / (60 + rank)`. Documents in both lists are naturally boosted. |
| **5. Cross-Encoder Reranking** | Scores candidates as `0.3 x RRF + 0.7 x keyword_coverage_ratio` (fraction of query words found in chunk). |
| **6. Deduplication** | Identical chunk texts are removed after reranking. |
| **7. Parent Doc Retrieval** | For the top 5 deduplicated chunks, the full parent section is substituted (truncated at 30,000 chars). |
| **8. Context Formatting** | `AnalystAgent` formats each document as a numbered block with source citation metadata. |

---

## 6. API Reference

All endpoints are served on `http://<host>:<port>`.

### POST `/api/ingest`
Trigger ingestion for one or more tickers.

```json
{
  "ticker": "NVDA,AAPL",
  "form_types": ["10-K", "10-Q", "8-K", "Earnings"]
}
```

### POST `/api/query`
Run a RAG query and receive ranked candidates with parent context.

**Request:**
```json
{
  "query": "What are the main revenue drivers?",
  "ticker": "NVDA",
  "form_type": "10-K",
  "top_k": 5
}
```

**Response:**
```json
{
  "candidates": [
    {
      "text": "...",
      "metadata": { "ticker": "NVDA", "form_type": "10-K", "item_name": "Business" },
      "score": 0.87,
      "parent_text": "..."
    }
  ]
}
```

### GET `/api/registry`
Returns the full `vector_db_registry.json` contents showing ingestion status for every ticker and form type.

### GET `/api/ingestion-progress?ticker=NVDA`
Returns ingestion progress records from SQLite (per-ticker, per-form-type, with timestamps).

### POST `/api/delete-ticker`
Delete all vector and metadata records for a ticker.
```json
{ "ticker": "NVDA" }
```

### POST `/api/eval`
Run the built-in MRR retrieval evaluation suite for a form type.
```json
{ "form_type": "10-K" }
```

### GET `/health`
Liveness probe. Returns `{"status": "ok"}` — used by Docker health-checks.

### GET `/sse`
The FastMCP server-sent events endpoint. MCP clients connect here to call the `doc_rag_search` tool.

### GET `/docs`
Auto-generated Swagger / OpenAPI interactive documentation for all REST endpoints.

---

## 7. Chroma Explorer UI

The React web UI is served at `http://<host>:<port>/chroma`.

### Left Sidebar

| Panel | Description |
|-------|-------------|
| **Ingest Filings** | Enter a ticker and select form types to trigger the full ingestion pipeline. |
| **Delete Ticker Data** | Select a ticker from a dropdown and remove all its embeddings from ChromaDB. |
| **Cached Registry** | Scrollable table showing every ingested ticker, form type, filing date, and status. |

### Main Tab Bar — Three Tabs

#### Tab 1: Search & RAG Pipeline
- Natural-language query input with a **Search** button.
- **Filter Ticker** and **Filter Form** dropdowns for scoping retrieval.
- **Candidates** slider (1-20) to control the number of results returned.
- A **6-step pipeline visualiser** — Metadata Filter → Hybrid (Vector/BM25) → RRF Ranker → Cross Encoder → Deduplicate → Parent Retrieval — with the active step highlighted.
- **Retrieved Candidates** panel: ranked chunks with content text, metadata badges, and relevance scores.

#### Tab 2: Evaluation Dashboard
Run the built-in MRR (Mean Reciprocal Rank) evaluation suite for a selected form type. Shows MRR score and per-query hit counts for benchmark questions covering Business, Risk Factors, MD&A, Financial Statements, and earnings call scenarios.

#### Tab 3: Database Inspector
Browse raw ChromaDB collection contents: document IDs, chunk text, and metadata. Useful for debugging ingestion output or verifying what has been embedded for a given ticker.

---

## 8. Development Stack

| Layer | Technology |
|-------|-----------|
| **API Framework** | FastAPI (Python) with uvicorn ASGI server |
| **MCP Protocol** | FastMCP 0.4+ (SSE transport) |
| **Vector Database** | ChromaDB `PersistentClient` — `sec_filings` collection |
| **Embedding Model** | Google Gemini `text-embedding-004` (via `google-genai`) |
| **Lexical Index** | `rank_bm25` (BM25Okapi, k1=1.5, b=0.75), serialized to JSON |
| **LLM Orchestration** | LangChain + LangGraph (MultiAgentSupervisor internal workflow) |
| **HTML Parser** | BeautifulSoup4 with regex fallback |
| **Relational DB** | SQLite (`consensus_reports.db`) for ingestion progress tracking |
| **Frontend** | React 19 (Vite 8) + Lucide React icons + Marked (Markdown rendering) |
| **Containerization** | Docker + Docker Compose (multi-stage build) |
| **Python** | >= 3.11, < 3.13 |
| **Node** | 20 LTS (frontend build stage only) |

---

## 9. Environment Variables

Create a `.env` file in the project root. Variables from `app/.env` are also loaded.

### Root `.env`

| Variable | Required | Description |
|----------|----------|-------------|
| `GOOGLE_API_KEY` | Yes | Google API key for Gemini embeddings (`text-embedding-004`) |
| `FILING_API_KEY` | Yes | API key for [filingapi.dev](https://filingapi.dev) (earnings call transcripts) |
| `GOOGLE_CLOUD_PROJECT` | Optional | GCP project ID (required when using Vertex AI) |
| `GOOGLE_CLOUD_LOCATION` | Optional | GCP region e.g. `us-central1` |
| `GOOGLE_GENAI_USE_VERTEXAI` | Optional | Set `True` to route Gemini calls through Vertex AI |
| `SSL_CERT_FILE` | Optional | Custom SSL certificate path. Windows paths are auto-cleared inside Linux containers by the server's self-healing startup code. |

### `app/.env` — Ingestion Depth

| Variable | Default | Description |
|----------|---------|-------------|
| `NUM_YEARS_TO_LOAD_10K` | `1` | Number of most recent 10-K annual reports to ingest |
| `NUM_QUARTERS_TO_LOAD_10Q` | `1` | Number of most recent 10-Q quarterly reports to ingest |
| `NUM_DAYS_TO_LOAD_8K` | `30` | Number of calendar days of 8-K filings to ingest |
| `NUM_QUARTERS_TO_LOAD_EARNINGS_CALLS` | `1` | Number of most recent earnings call quarters to ingest |

> **Tip**: The `app/.env` defaults are conservative for fast startup. To build a deep historical knowledge base, use higher values — e.g. `NUM_YEARS_TO_LOAD_10K=5`, `NUM_QUARTERS_TO_LOAD_10Q=20`, `NUM_DAYS_TO_LOAD_8K=700`.

---

## 10. Setup & Execution

### Prerequisites
- Python >= 3.11, < 3.13
- Node.js 20 LTS
- `pip` or `uv`

### Step 1 — Install Python dependencies

```bash
cd document-search-app
pip install --upgrade pip
pip install "torch>=2.8.0" --index-url https://download.pytorch.org/whl/cpu
pip install fastapi uvicorn[standard] fastmcp chromadb langchain langchain-chroma \
    langchain-google-genai google-genai rank-bm25 beautifulsoup4 pypdf \
    sentence-transformers python-dotenv requests feedparser
```

Or with `uv`:
```bash
uv pip install -r pyproject.toml
```

### Step 2 — Build the React frontend

```bash
cd frontend
npm install
npm run build
cd ..
```

The built assets land in `frontend/dist/`. The Python server automatically serves them at `/chroma` when this directory exists.

### Step 3 — Configure environment variables

```env
# .env (project root)
GOOGLE_API_KEY=your_google_api_key
FILING_API_KEY=your_filingapi_dev_key
```

### Step 4 — Start the server

```bash
PYTHONPATH=. python app/mcp_server/document_search.py
```

The server starts on port `8010` (default).

| URL | Description |
|-----|-------------|
| `http://<host>:<port>/chroma` | Chroma Explorer web UI |
| `http://<host>:<port>/sse` | MCP SSE endpoint |
| `http://<host>:<port>/docs` | Swagger API docs |
| `http://<host>:<port>/health` | Health check |

### Step 5 — Connect an LLM agent (optional)

```python
from langchain_mcp_adapters.client import MultiServerMCPClient

client = MultiServerMCPClient({
    "document-search": {
        "url": "http://<host>:<port>/sse",
        "transport": "sse"
    }
})
tools = await client.get_tools()
# tools includes: rag_doc_search(query, ticker, form_type) -> str
```

---

## 11. Docker Deployment

The project ships with a multi-stage [Dockerfile](Dockerfile) and a [docker-compose.yml](docker-compose.yml).

### Build Strategy

| Stage | Base Image | Purpose |
|-------|-----------|---------|
| `frontend-builder` | `node:20-alpine` | Compile React/Vite frontend to `frontend/dist/` |
| `backend` | `python:3.12-slim` | Install Python deps + copy app + serve everything |

CPU-only PyTorch is installed first (from the PyTorch CPU wheel index) to avoid pulling the ~2GB CUDA build.

### Volume Mounts

| Host Path | Container Path | Purpose |
|-----------|---------------|---------|
| `./app/database` | `/app/app/database` | ChromaDB SQLite + BM25 JSON + download staging (persisted) |
| `./app/vector_db_registry.json` | `/app/app/vector_db_registry.json` | Ingestion registry (persisted) |
| `./app/logs` | `/app/app/logs` | Server log files (persisted) |

> **Important**: Volume mounts ensure your ingested ChromaDB data survives container rebuilds and restarts.

### Build & Run

```bash
# Build the image and start the container
docker compose up --build -d

# Follow logs
docker compose logs -f

# Stop
docker compose down
```

### Access Points

| URL | Description |
|-----|-------------|
| `http://<host>:<port>/chroma` | Chroma Explorer web UI |
| `http://<host>:<port>/sse` | MCP SSE endpoint |
| `http://<host>:<port>/docs` | Swagger API documentation |
| `http://<host>:<port>/health` | Docker health check probe |

> **Note**: The first build takes 15-30+ minutes due to the ML dependency stack. Subsequent builds are fully layer-cached as long as `pyproject.toml` does not change.

### Integration with Stock Analyst Consensus AI Suite

This `document-search-app` Docker compose configuration creates an external network named `doc-search-network`.
The Stock Analyst Consensus AI Suite connects to this network to access the Document Search MCP server.

To run both applications using Docker:

1.  **Start the Document Search MCP Server**:
    Navigate to the `document-search-app` directory and start its container (which creates the shared network):
    ```bash
    cd document-search-app
    docker compose up --build -d
    ```

2.  **Start the Stock Analysis App**:
    Navigate to the `stock-analysis-app` directory and start its container:
    ```bash
    cd stock-analysis-app
    docker compose up --build -d
    ```
    This spins up the `stock-analysis` service, which connects to the external `doc-search-network` and automatically communicates with the MCP server at `http://<host>:<port>/sse`.

---

## Related Project

**[Stock Analyst Consensus AI Suite](https://github.com/skawakamNY/stock-analysis-app)** — The AI-powered equity research platform that uses this Document Search MCP Server as its knowledge-retrieval backbone. It deploys a coordinated team of seven specialist AI agents (Research, Financial, Risk, News, Valuation, Summary, Committee) backed by Google Gemini 2.5 and LangGraph to produce institutional-grade investment reports for any publicly traded company. The MCP server in this project originally evolved from the document retrieval subsystem of that suite.
