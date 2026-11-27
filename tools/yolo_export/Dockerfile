# TFLite export of the dashboard detector (Ultralytics exports TFLite on
# Linux/macOS only). Built once by tools/publish_dashboard_model.ps1.
# Ultralytics 8.4.55 = the training version; its TFLite path is onnx2tf +
# TensorFlow, installed here so the export does not pip-install at run time
# (8.4.220's LiteRT path hung for 2 h resolving litert-torch, 27/11/2026).
# No apt: deb.debian.org is unreachable from this network (27/11/2026), so
# OpenCV is the headless wheel, which needs no system libGL.
FROM python:3.12-slim
RUN pip install --no-cache-dir torch torchvision --index-url https://download.pytorch.org/whl/cpu
RUN pip install --no-cache-dir "ultralytics==8.4.55" "tensorflow-cpu==2.19.0" "tf_keras==2.19.0" \
    "onnx==1.17.0" "onnx2tf==1.27.10" "onnxslim>=0.1.46" "sng4onnx>=1.0.1" "onnx_graphsurgeon>=0.3.26" \
    "ai-edge-litert>=1.2.0" "onnxruntime>=1.20" "protobuf>=5,<6" \
 && pip uninstall -y opencv-python \
 && pip install --no-cache-dir opencv-python-headless \
 && python -c "import cv2, ultralytics, tensorflow; print(cv2.__version__, ultralytics.__version__, tensorflow.__version__)"
WORKDIR /work
