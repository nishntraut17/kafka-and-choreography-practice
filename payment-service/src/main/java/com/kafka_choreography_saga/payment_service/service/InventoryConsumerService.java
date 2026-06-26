package com.kafka_choreography_saga.payment_service.service;

import org.springframework.kafka.annotation.KafkaListener;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.stereotype.Service;

@Service
public class InventoryConsumerService {

    private final KafkaTemplate<String,String> kafkaTemplate;

    InventoryConsumerService(KafkaTemplate<String,String> kafkaTemplate) {
        this.kafkaTemplate = kafkaTemplate;
    }

    @KafkaListener(
            topics = "inventory-status",
            groupId = "inventory-group"
    )
    public void consume(String message) {
        System.out.println("Received: " + message);
        kafkaTemplate.send("payment-status","payment charged");
    }
}
