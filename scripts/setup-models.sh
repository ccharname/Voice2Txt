#!/bin/bash
# Download and install sherpa-onnx ASR models for Voice2Txt 2.0
set -e

MODELS_DIR="$HOME/Library/Application Support/Voice2Txt/models"
mkdir -p "$MODELS_DIR"

STREAMING_MODEL="sherpa-onnx-streaming-paraformer-bilingual-zh-en"
OFFLINE_MODEL="sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17"
BASE_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models"

# Download and extract streaming Paraformer
if [ ! -f "$MODELS_DIR/$STREAMING_MODEL/encoder.int8.onnx" ]; then
    echo "Downloading streaming Paraformer model (~226MB)..."
    curl -L -o "/tmp/$STREAMING_MODEL.tar.bz2" "$BASE_URL/$STREAMING_MODEL.tar.bz2"
    echo "Extracting..."
    tar xjf "/tmp/$STREAMING_MODEL.tar.bz2" -C "$MODELS_DIR"
    rm "/tmp/$STREAMING_MODEL.tar.bz2"
    echo "Streaming model installed."
else
    echo "Streaming model already exists."
fi

# Download and extract SenseVoice
if [ ! -f "$MODELS_DIR/$OFFLINE_MODEL/model.int8.onnx" ]; then
    echo "Downloading SenseVoice model (~228MB)..."
    curl -L -o "/tmp/$OFFLINE_MODEL.tar.bz2" "$BASE_URL/$OFFLINE_MODEL.tar.bz2"
    echo "Extracting..."
    tar xjf "/tmp/$OFFLINE_MODEL.tar.bz2" -C "$MODELS_DIR"
    rm "/tmp/$OFFLINE_MODEL.tar.bz2"
    echo "SenseVoice model installed."
else
    echo "SenseVoice model already exists."
fi

echo ""
echo "Models installed at: $MODELS_DIR"
echo "  Streaming: $MODELS_DIR/$STREAMING_MODEL/"
echo "  Offline:   $MODELS_DIR/$OFFLINE_MODEL/"
ls -lh "$MODELS_DIR/$STREAMING_MODEL/"*.onnx 2>/dev/null
ls -lh "$MODELS_DIR/$OFFLINE_MODEL/"*.onnx 2>/dev/null
