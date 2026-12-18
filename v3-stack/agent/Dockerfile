FROM python:3.12-alpine

# Run the agent as a non-root user for minimal container privileges
RUN adduser -D -H anagtia

WORKDIR /app
COPY agent.py .

USER anagtia
EXPOSE 8080

CMD ["python3", "agent.py"]