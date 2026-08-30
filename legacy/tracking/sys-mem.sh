#!/bin/bash
# Tracks memory usage as a percentage of total memory every 60 seconds into a file

INTERVAL=60 # Interval in seconds
DIR="/var/log/pye/tracking/sys/mem"
CURRENT_DATE=$(date +%s)

# Function as executed by ElastPro script
command() {
    return $(free -m | awk 'NR==2{ total=$2 ; used=$3 } END { print used/total*100}')
}

# Ensure dir exists
mkdir -p $DIR

while true; do
    echo "$(date +%s),$(command)" >> "$DIR/$CURRENT_DATE.log"
    sleep $INTERVAL
done
