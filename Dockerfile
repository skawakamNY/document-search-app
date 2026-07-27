# ── Stage 1: Build the React frontend ────────────────────────────────────────
FROM node:20-alpine AS frontend-builder

WORKDIR /frontend

# Install deps first (layer-cached)
COPY frontend/package.json frontend/package-lock.json ./
RUN npm ci

# Copy source and build
COPY frontend/ ./
RUN npm run build

# ── Stage 2: Python backend ───────────────────────────────────────────────────
FROM python:3.12-slim AS backend

# System deps needed by ChromaDB, torch (CPU-only), and sentence-transformers
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        libgomp1 \
        libglib2.0-0 \
        libsm6 \
        libxrender1 \
        libxext6 \
        curl \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Copy pyproject.toml so we can extract the dependency list
COPY pyproject.toml ./

# Install pip and build tools.
# CPU-only torch is installed first to avoid pulling the large CUDA build.
# Then all remaining project dependencies are installed via pip from pyproject.toml.
RUN pip install --upgrade pip setuptools wheel && \
    pip install --no-cache-dir \
        "torch>=2.8.0" --index-url https://download.pytorch.org/whl/cpu && \
    pip install --no-cache-dir ".[all]" 2>/dev/null || \
    pip install --no-cache-dir \
        "anthropic>=0.69.0" \
        "beautifulsoup4>=4.14.2" \
        "chromadb>=1.1.0" \
        "feedparser>=6.0.12" \
        "google-genai>=1.41.0" \
        "google-generativeai>=0.8.5" \
        "langchain>=0.3.27" \
        "langchain-core>=0.3.76" \
        "langchain-community>=0.3.30" \
        "langchain-chroma>=0.2.6" \
        "langchain-openai>=0.3.33" \
        "langchain-text-splitters>=0.3.11" \
        "langchain-huggingface>=1.0.0" \
        "langchain-ollama>=1.0.0" \
        "langchain-anthropic>=1.0.1" \
        "langchain-experimental>=0.0.42" \
        "litellm>=1.77.5" \
        "numpy>=2.3.3" \
        "pandas>=2.3.3" \
        "python-dotenv>=1.1.1" \
        "requests>=2.32.5" \
        "sentence-transformers>=5.1.1" \
        "setuptools>=80.9.0" \
        "tiktoken>=0.11.0" \
        "tqdm>=4.67.1" \
        "transformers>=4.56.2" \
        "groq>=0.33.0" \
        "cryptography>=45.0.0" \
        "httpx>=0.28.1" \
        "httpcore>=1.0.9" \
        "certifi>=2026.6.17" \
        "langchain-google-genai>=4.2.7" \
        "pypdf>=6.14.2" \
        "rank-bm25>=0.2.2" \
        "mcp>=0.9.0" \
        "fastmcp>=0.4.1" \
        "fastapi[standard]>=0.115.0" \
        "uvicorn[standard]>=0.30.0" \
        "pydantic>=2.0.0" \
        "psutil>=7.1.0" \
        "openai>=1.109.1,<2" \
        "scikit-learn>=1.7.2" \
        "scipy>=1.16.2"

# Copy application source
COPY app/ ./app/

# Copy the pre-built frontend into the expected location
COPY --from=frontend-builder /frontend/dist ./frontend/dist

# Create writable runtime directories (can be overridden by volume mounts)
RUN mkdir -p app/database app/logs

# Expose the backend port
EXPOSE 8010

# Default environment variables (can be overridden at runtime)
ENV PYTHONUNBUFFERED=1
ENV PYTHONDONTWRITEBYTECODE=1
# Ensure the app package is importable
ENV PYTHONPATH=/app

# Run the server
CMD ["python", "app/mcp_server/document_search.py"]

