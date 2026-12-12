#!/usr/bin/env bash
# EFT 2.2 · HTTPS por CloudFront delante de Caddy (la red de Duoc bloquea sslip.io).
# Se ejecuta en AWS CloudShell (credenciales del Learner Lab):
#   bash infra/cloudfront.sh [origen]        # origen por defecto: 3-215-113-161.sslip.io
# Si el Learner Lab rechaza CloudFront, crea el plan B del enunciado: HTTP API de API Gateway (ANY /{proxy+}).
set -uo pipefail
ORIGEN="${1:-3-215-113-161.sslip.io}"
REGION=us-east-1

probar() {  # probar <url base>
  echo "  GET  /api/health           -> $(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$1/api/health")  (esperado 200)"
  echo "  POST /api/predict sin clave -> $(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -X POST "$1/api/predict")  (esperado 401)"
}

# ¿Ya existe una distribución para este origen? (por ejemplo, creada a mano)
EXISTE=$(aws cloudfront list-distributions --query "DistributionList.Items[?Origins.Items[0].DomainName=='$ORIGEN'].[Id,DomainName]" --output text 2>/dev/null | head -1)
if [ -n "$EXISTE" ] && [ "$EXISTE" != "None" ]; then
  ID=$(echo "$EXISTE" | awk '{print $1}'); DOMINIO=$(echo "$EXISTE" | awk '{print $2}')
  echo "Ya existe la distribución $ID: https://$DOMINIO"
else
  CONFIG=$(mktemp)
  cat > "$CONFIG" <<JSON
{
  "CallerReference": "nexo-eft-$(date +%s)",
  "Comment": "Nexo EFT: HTTPS delante de Caddy ($ORIGEN)",
  "Enabled": true,
  "Origins": {"Quantity": 1, "Items": [{
    "Id": "caddy", "DomainName": "$ORIGEN",
    "CustomOriginConfig": {"HTTPPort": 80, "HTTPSPort": 443, "OriginProtocolPolicy": "https-only",
      "OriginSslProtocols": {"Quantity": 1, "Items": ["TLSv1.2"]}, "OriginReadTimeout": 60, "OriginKeepaliveTimeout": 5}}]},
  "DefaultCacheBehavior": {
    "TargetOriginId": "caddy",
    "ViewerProtocolPolicy": "redirect-to-https",
    "AllowedMethods": {"Quantity": 7, "Items": ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"],
      "CachedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"]}},
    "CachePolicyId": "4135ea2d-6df8-44a3-9df3-4b5a84be39ad",
    "OriginRequestPolicyId": "b689b0a8-53d0-40ab-baf2-68738e2966ac",
    "Compress": true
  },
  "PriceClass": "PriceClass_100",
  "HttpVersion": "http2"
}
JSON
  # CachePolicyId = CachingDisabled · OriginRequestPolicyId = AllViewerExceptHostHeader (políticas administradas de AWS)
  if SALIDA=$(aws cloudfront create-distribution --distribution-config "file://$CONFIG" --query 'Distribution.[Id,DomainName]' --output text 2>&1); then
    ID=$(echo "$SALIDA" | awk '{print $1}'); DOMINIO=$(echo "$SALIDA" | awk '{print $2}')
    echo "Distribución creada: $ID · https://$DOMINIO"
  else
    echo "CloudFront rechazado por el Learner Lab:"; echo "$SALIDA"
    echo; echo "==> Plan B: HTTP API de API Gateway"
    API=$(aws apigatewayv2 create-api --region $REGION --name nexo-eft --protocol-type HTTP --query ApiId --output text) || exit 1
    INT=$(aws apigatewayv2 create-integration --region $REGION --api-id "$API" --integration-type HTTP_PROXY \
          --integration-method ANY --integration-uri "https://$ORIGEN/{proxy}" --payload-format-version 1.0 --query IntegrationId --output text)
    RAIZ=$(aws apigatewayv2 create-integration --region $REGION --api-id "$API" --integration-type HTTP_PROXY \
          --integration-method ANY --integration-uri "https://$ORIGEN/" --payload-format-version 1.0 --query IntegrationId --output text)
    aws apigatewayv2 create-route --region $REGION --api-id "$API" --route-key 'ANY /{proxy+}' --target "integrations/$INT" >/dev/null
    aws apigatewayv2 create-route --region $REGION --api-id "$API" --route-key 'ANY /' --target "integrations/$RAIZ" >/dev/null
    aws apigatewayv2 create-stage --region $REGION --api-id "$API" --stage-name '$default' --auto-deploy >/dev/null
    URL="https://$API.execute-api.$REGION.amazonaws.com"
    sleep 5; echo "Plan B listo: $URL"; probar "$URL"; exit 0
  fi
fi

echo "Esperando a que la distribución quede Deployed (unos 5 minutos)..."
aws cloudfront wait distribution-deployed --id "$ID" && echo "Deployed."
echo; echo "LISTO: https://$DOMINIO"
probar "https://$DOMINIO"
